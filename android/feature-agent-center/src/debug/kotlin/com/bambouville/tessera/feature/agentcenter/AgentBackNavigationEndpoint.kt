package com.bambouville.tessera.feature.agentcenter

import com.bambouville.tessera.agent.platform.*
import com.bambouville.tessera.core.bridge.SharedAgentIntegrationInstallOutcome
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import java.util.UUID

/** Host-free navigation fixture shared by feature and real-app instrumentation.
 * Only a synthetic lifecycle/process proof is available; every I/O action refuses.
 */
class AgentBackNavigationEndpoint : AgentSessionEndpoint {
    override val key = AgentSessionKey(UUID.randomUUID().toString(), 1)
    override val binding = MutableStateFlow(AgentEndpointBinding(key,
        UUID.randomUUID().toString(), AgentEndpointTransport.SSH_TMUX,
        hostDisplayLabel = "back fixture", tmuxSession = "fixture", windowID = "@1", paneID = "%2"))
    override val capabilities = MutableStateFlow(AgentEndpointCapabilities(lifecycleFeed = true))
    override val lifecycleFrames = MutableSharedFlow<AgentLifecycleFrame>(replay = 1)
    val sessionID = UUID.randomUUID().toString()
    val threadKey: String get() = canonicalAgentThreadKey(binding.value.hostID, "claude", sessionID)

    suspend fun publish() {
        lifecycleFrames.emit(AgentLifecycleFrame(binding.value,
            """{"version":9,"provider":"claude","event":"SessionStart","state":"idle","timestampNs":"1","sessionId":"$sessionID","agentPid":102,"transcriptRef":"b3BhcXVl"}""".encodeToByteArray()))
    }

    override suspend fun proveProcess(binding: AgentEndpointBinding, claimedPID: Int,
        provider: AgentProofProvider, requireForeground: Boolean): AgentEndpointResult<AgentProcessProof> =
        AgentEndpointResult.Success(AgentProcessProof(setOf(101, 102, 103), provider, "back-fixture-start"))
    override suspend fun inspect(binding: AgentEndpointBinding): AgentEndpointResult<AgentTerminalObservation> = unavailable()
    override suspend fun processDiscoveryScope(binding: AgentEndpointBinding): AgentEndpointResult<AgentProcessDiscoveryScope> = unavailable()
    override suspend fun discoverProcesses(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentProcessDiscoverySnapshot> = unavailable()
    override suspend fun probeIntegration(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentIntegrationStatus> = unavailable()
    override suspend fun readIntegrationConfigs(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentIntegrationConfigSnapshots> = unavailable()
    override suspend fun installIntegration(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<SharedAgentIntegrationInstallOutcome> = unavailable()
    override suspend fun inspectCurrentShell(binding: AgentEndpointBinding, command: AgentIntegrationCommand): AgentEndpointResult<AgentCurrentShellStatus> = unavailable()
    override suspend fun activateCurrentShell(binding: AgentEndpointBinding, expectedProcessIDs: Set<Int>, command: AgentShellActivationCommand): AgentEndpointResult<Unit> = unavailable()
    override suspend fun validatedDirectories(binding: AgentEndpointBinding): AgentEndpointResult<List<String>> = unavailable()
    override suspend fun execute(binding: AgentEndpointBinding, request: AgentExecRequest): AgentEndpointResult<AgentRemoteExecStream> = unavailable()
    override suspend fun sendInput(binding: AgentEndpointBinding, bytes: ByteArray): AgentEndpointResult<Unit> = unavailable()
    override suspend fun sendSemanticKey(binding: AgentEndpointBinding, key: AgentSemanticKey): AgentEndpointResult<Unit> = unavailable()
    override suspend fun focus(binding: AgentEndpointBinding): AgentEndpointResult<Unit> = unavailable()
    override suspend fun placeTmux(binding: AgentEndpointBinding, placement: AgentTmuxPlacement): AgentEndpointResult<AgentTmuxPlacementReceipt> = unavailable()
    override suspend fun launchTmux(binding: AgentEndpointBinding, placement: AgentTmuxPlacement, requestID: String, request: ByteArray): AgentEndpointResult<AgentTmuxLaunchReceipt> = unavailable()
    override fun close() {}
    private fun unavailable() = AgentEndpointResult.Unavailable("host-free back navigation fixture")
}
