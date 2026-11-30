package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.SharedBackendCommand
import com.bambouville.tessera.core.bridge.SharedChallengeDecision
import com.bambouville.tessera.core.bridge.SharedConnectionIntent
import com.bambouville.tessera.core.bridge.SharedSessionEvent
import com.bambouville.tessera.core.bridge.SharedSessionState
import com.bambouville.tessera.core.bridge.SharedTmuxSnapshot
import com.bambouville.tessera.data.SavedHost
import com.bambouville.tessera.data.SessionRestoreRepository
import com.bambouville.tessera.data.TmuxModes
import com.bambouville.tessera.data.TransportKinds
import com.bambouville.tessera.design.DisplayText
import com.bambouville.tessera.networking.SshAuthentication
import com.bambouville.tessera.networking.SshEndpoint
import com.bambouville.tessera.networking.SshRouteHop
import java.lang.reflect.InvocationTargetException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.Continuation
import kotlin.coroutines.intrinsics.suspendCoroutineUninterceptedOrReturn
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A session whose transport dropped while it was off screen parks its
 * reconnect until it is shown. Opening the host starts a connect of its own,
 * and the same show wakes the parked attempt.
 */
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class SessionReconnectLadderTest {
    private val dispatcher = StandardTestDispatcher()
    private val scopes = mutableListOf<CoroutineScope>()
    private val submissions = mutableMapOf<SshSessionController, Int>()

    @After fun cancelScopes() {
        scopes.forEach { it.coroutineContext[Job]?.cancel() }
    }

    @Test fun openingAHostWhileItsReconnectIsParkedKeepsTheOpeningConnect() {
        val controller = parkedController()
        controller.scheduleReconnect("transport_disconnected")
        dispatcher.scheduler.advanceTimeBy(10_000)
        dispatcher.scheduler.runCurrent()
        @Suppress("UNCHECKED_CAST")
        val state = controller.privateValue("mutableState") as MutableStateFlow<SshSessionUiState>
        assertEquals(SshSessionUiState.Disconnected, state.value)

        controller.connect()
        val opening = controller.privateValue("currentIntent") as SharedConnectionIntent
        controller.presentTerminal()
        dispatcher.scheduler.advanceTimeBy(10_000)
        dispatcher.scheduler.runCurrent()

        assertSame(
            "the parked attempt must not replace the connect that opened the host",
            opening,
            controller.privateValue("currentIntent"),
        )
        assertNull(controller.privateValue("reconnectJob"))
    }

    @Test fun aParkedReconnectStillConnectsWhenNothingElseDid() {
        val controller = parkedController()
        controller.scheduleReconnect("transport_disconnected")
        dispatcher.scheduler.advanceTimeBy(10_000)
        dispatcher.scheduler.runCurrent()
        assertNull(controller.privateValue("currentIntent"))

        controller.presentTerminal()
        dispatcher.scheduler.advanceTimeBy(10_000)
        dispatcher.scheduler.runCurrent()

        assertTrue(controller.privateValue("currentIntent") is SharedConnectionIntent)
        assertNull(controller.privateValue("reconnectJob"))
    }

    @Test fun agentDemandResumesAParkedTransportAcrossAllFourModes() {
        for (transport in listOf(TransportKinds.SSH, TransportKinds.MOSH)) {
            for (tmux in listOf(TmuxModes.OFF, TmuxModes.AUTOMATIC)) {
                val controller = parkedController(transport, tmux)
                controller.scheduleReconnect("transport_disconnected")
                advance(250)
                assertEquals(SshSessionUiState.Disconnected, controller.uiState())
                controller.setAgentCenterReconnectDemand(true)
                dispatcher.scheduler.runCurrent()
                assertEquals(1, submissions.getValue(controller))
                assertNull(controller.privateValue("reconnectJob"))
            }
        }
    }

    @Test fun networkChangeCutsBackoffAndConsumesOneAttempt() {
        val controller = parkedController()
        controller.setAgentCenterReconnectDemand(true)
        controller.scheduleReconnect("transport_disconnected")
        advance(40)
        assertEquals(0, submissions.getValue(controller))
        controller.setReconnectNetwork(generation = 1, available = true)
        dispatcher.scheduler.runCurrent()
        assertEquals(1, submissions.getValue(controller))
        assertEquals(1, controller.privateValue("reconnectAttempt"))

        // The next attempt fails on the same network while still in use.
        controller.setPrivate("currentIntent", null)
        controller.scheduleReconnect("transport_disconnected")
        controller.setReconnectNetwork(generation = 1, available = true)
        advance(499)
        assertEquals(1, submissions.getValue(controller))
        advance(1)
        assertEquals(2, submissions.getValue(controller))
    }

    @Test fun terminalNetworkFailuresGetOneExtraAttemptPerRecovery() {
        for (exhausted in listOf(false, true)) {
            val controller = parkedController()
            controller.setAgentCenterReconnectDemand(true)
            controller.setPrivate("lastFailureWasNetwork", true)
            if (exhausted) controller.setPrivate("reconnectAttempt", 5)
            repeat(2) { index ->
                controller.scheduleReconnect("ssh_connection_failed", networkOnly = !exhausted)
                advance(60_000)
                assertEquals(index, submissions.getValue(controller))
                controller.setReconnectNetwork(generation = index.toLong() + 1, available = true)
                dispatcher.scheduler.runCurrent()
                assertEquals(index + 1, submissions.getValue(controller))
                controller.setPrivate("currentIntent", null)
            }
        }
    }

    @Test fun restoreAndParkedNetworkWakeShareOneTransportReservationInEitherOrder() {
        for (wakeFirst in listOf(false, true)) {
            val controller = parkedController()
            controller.scheduleReconnect("transport_disconnected")
            advance(250)
            controller.setAgentCenterReconnectDemand(true)
            controller.setReconnectNetwork(generation = 1, available = true)
            if (wakeFirst) dispatcher.scheduler.runCurrent()
            controller.reconnectForRestore()
            val reservation = controller.privateValue("currentIntent")
            advance(60_000)
            assertTrue(reservation is SharedConnectionIntent)
            assertSame(reservation, controller.privateValue("currentIntent"))
            assertEquals(1, submissions.getValue(controller))
            assertNull(controller.privateValue("reconnectJob"))
        }
    }

    @Test fun aWakeDuringTeardownWaitsForThePriorConnection() {
        val controller = parkedController()
        val priorConnection = Job()
        controller.setPrivate("connectionJob", priorConnection)
        controller.setAgentCenterReconnectDemand(true)
        controller.scheduleReconnect("transport_disconnected")
        controller.setReconnectNetwork(generation = 1, available = true)
        dispatcher.scheduler.runCurrent()
        assertEquals(0, submissions.getValue(controller))
        priorConnection.complete()
        dispatcher.scheduler.runCurrent()
        assertEquals(1, submissions.getValue(controller))
    }

    @Test fun aNetworkWakeCannotUnparkAnUnusedTabOrRunBehindTheLock() {
        val controller = parkedController()
        controller.scheduleReconnect("transport_disconnected")
        advance(250)
        controller.setReconnectNetwork(generation = 1, available = true)
        advance(60_000)
        assertEquals(SshSessionUiState.Disconnected, controller.uiState())
        assertEquals(0, submissions.getValue(controller))

        controller.setReconnectLocked(true)
        controller.setAgentCenterReconnectDemand(true)
        dispatcher.scheduler.runCurrent()
        assertEquals(0, submissions.getValue(controller))
        controller.setReconnectLocked(false)
        dispatcher.scheduler.runCurrent()
        assertEquals(1, submissions.getValue(controller))
    }

    @Test fun agentOnlyPasswordReconnectParksBeforeSubmittingAndResumesOncePresented() {
        val controller = parkedController()
        val reasons = mutableListOf<String>()
        controller.captureParkReasons(reasons)
        val route: suspend () -> List<SshRouteHop> = {
            listOf(SshRouteHop("hop", SshEndpoint("fixture.invalid", 22), "fixture", SshAuthentication.Password))
        }
        controller.setPrivate("loadConnectionRoute", route)
        controller.setAgentCenterReconnectDemand(true)
        controller.scheduleReconnect("transport_disconnected")
        advance(250)
        assertEquals(SshSessionUiState.Disconnected, controller.uiState())
        assertEquals(listOf("needs-user"), reasons)

        controller.setReconnectNetwork(generation = 1, available = true)
        controller.reconnectForRestore()
        advance(60_000)
        assertEquals(0, submissions.getValue(controller))
        controller.presentTerminal()
        advance(60_000)
        assertEquals(1, submissions.getValue(controller))
    }

    @Test fun unexpectedPrimaryChallengeAlsoParksUntilTheTerminalIsPresented() {
        val controller = parkedController()
        val reasons = mutableListOf<String>()
        controller.captureParkReasons(reasons)
        controller.setAgentCenterReconnectDemand(true)
        controller.scheduleReconnect("transport_disconnected")
        advance(250)
        assertEquals(1, submissions.getValue(controller))

        val deferred = runCatching {
            controller.callPrivate("deferHiddenReconnectChallenge", java.lang.Boolean.TYPE, true)
        }.exceptionOrNull()
        assertTrue(deferred is CancellationException)
        controller.transportDropped()
        assertEquals(listOf("needs-user"), reasons)
        controller.setReconnectNetwork(generation = 1, available = true)
        advance(60_000)
        assertEquals(1, submissions.getValue(controller))
        controller.presentTerminal()
        advance(60_000)
        assertEquals(2, submissions.getValue(controller))
    }

    @Test fun lockingDuringAnAgentReconnectPromptWithdrawsAndParksIt() {
        val controller = parkedController()
        val reasons = mutableListOf<String>()
        controller.captureParkReasons(reasons)
        controller.setAgentCenterReconnectDemand(true)
        controller.scheduleReconnect("transport_disconnected")
        advance(250)
        controller.presentTerminal()
        val decision = CompletableDeferred<Boolean>()
        controller.setPrivate("agentReconnectDecision", decision)

        controller.setReconnectLocked(true)
        assertTrue(decision.isCancelled)
        assertEquals(listOf("needs-user"), reasons)
        controller.transportDropped()
        advance(60_000)
        assertEquals(1, submissions.getValue(controller))
        controller.setReconnectLocked(false)
        dispatcher.scheduler.runCurrent()
        assertEquals(2, submissions.getValue(controller))
    }

    @Test fun refusingAnyPromptStopsAutomaticRetriesUntilTheUserConnects() {
        for (field in listOf("pendingCredential", "pendingHostKey", "pendingOwnerAuthorization")) {
            val controller = parkedController()
            controller.presentTerminal()
            controller.connect()
            dispatcher.scheduler.runCurrent()
            val intent = controller.privateValue("currentIntent") as SharedConnectionIntent
            val challengeId = UUID.randomUUID()
            val (challenge, decision) = when (field) {
                "pendingCredential" -> CredentialChallenge(
                    "hop", "fixture", "fixture.invalid", challengeId, intent.requestId, intent.policyGeneration,
                ) to SharedChallengeDecision.CANCEL
                "pendingHostKey" -> HostKeyChallenge(
                    "fixture.invalid", 22, "fixture", "fixture", false, false, null, challengeId,
                    intent.requestId, intent.policyGeneration,
                ) to SharedChallengeDecision.REJECT
                else -> OwnerAuthorizationChallenge(
                    challengeId, intent.requestId, intent.policyGeneration, DisplayText.Verbatim("fixture"),
                ) to SharedChallengeDecision.REJECT
            }
            val pendingField = controller.javaClass.getDeclaredField(field).apply { isAccessible = true }
            val pending = pendingField.type.getDeclaredConstructor(challenge.javaClass)
                .apply { isAccessible = true }.newInstance(challenge)
            pendingField.set(controller, pending)
            controller.callPrivate(
                "applyChallengeDecision", SharedBackendCommand.SubmitChallengeResponse::class.java,
                SharedBackendCommand.SubmitChallengeResponse(challengeId, intent.requestId, intent.policyGeneration, decision),
            )
            controller.transportDropped()
            controller.setAgentCenterReconnectDemand(true)
            controller.setReconnectNetwork(generation = 1, available = true)
            controller.reconnectForRestore()
            advance(60_000)
            assertEquals(SshSessionUiState.Disconnected, controller.uiState())
            assertEquals(1, submissions.getValue(controller))
            assertNull(controller.privateValue("reconnectJob"))

            controller.connect()
            dispatcher.scheduler.runCurrent()
            assertEquals(2, submissions.getValue(controller))
            assertEquals(false, controller.privateValue("reconnectStoppedByUser"))
        }
    }

    @Test fun fiveQuickConnectDropCyclesExhaustTheStableNetworkLadder() {
        val controller = parkedController()
        controller.setAgentCenterReconnectDemand(true)
        controller.transportDropped()
        for (rung in 1..5) {
            val delay = 250L shl (rung - 1)
            advance(delay - 1)
            assertEquals(rung - 1, submissions.getValue(controller))
            advance(1)
            assertEquals(rung, submissions.getValue(controller))
            controller.transportConnected()
            advance(100)
            assertEquals(rung, controller.privateValue("reconnectAttempt"))
            controller.transportDropped()
        }
        advance(60_000)
        assertTrue(controller.uiState() is SshSessionUiState.Failed)
        assertEquals(5, submissions.getValue(controller))
    }

    @Test fun tenSecondsConnectedResetsTheLadderAndPublishesHealthOnce() {
        val controller = parkedController()
        var healthEvents = 0
        controller.onReconnectHealthy = { healthEvents++ }
        controller.setAgentCenterReconnectDemand(true)
        controller.setPrivate("reconnectAttempt", 3)
        controller.connect()
        dispatcher.scheduler.runCurrent()
        controller.transportConnected()
        advance(5_000)
        controller.transportConnected()
        advance(4_999)
        assertEquals(3, controller.privateValue("reconnectAttempt"))
        assertEquals(0, healthEvents)
        advance(1)
        assertEquals(0, controller.privateValue("reconnectAttempt"))
        assertEquals(1, healthEvents)
        controller.transportDropped()
        advance(249)
        assertEquals(1, submissions.getValue(controller))
        advance(1)
        assertEquals(2, submissions.getValue(controller))
    }

    private fun advance(millis: Long) {
        dispatcher.scheduler.advanceTimeBy(millis)
        dispatcher.scheduler.runCurrent()
    }

    @Suppress("UNCHECKED_CAST")
    private fun SshSessionController.reconnectInputs() =
        privateValue("reconnectInputs") as MutableStateFlow<SessionReconnectInputs>

    private fun SshSessionController.presentTerminal() {
        val inputs = reconnectInputs()
        inputs.value = inputs.value.copy(presented = true)
    }

    @Suppress("UNCHECKED_CAST")
    private fun SshSessionController.uiState() =
        (privateValue("mutableState") as MutableStateFlow<SshSessionUiState>).value

    private fun SshSessionController.captureParkReasons(reasons: MutableList<String>) {
        val record: (String, Map<String, String>) -> Unit = { event, values ->
            if (event == "session_reconnect_parked") reasons.add(values.getValue("reason"))
        }
        setPrivate("reconnectDiagnosticOverride", record)
    }

    private fun SshSessionController.transportConnected() = callPrivate("noteReconnectConnected")

    private fun SshSessionController.transportDropped() = runBlocking {
        suspendCoroutineUninterceptedOrReturn<Unit> { continuation ->
            val controller = this@transportDropped
            val method = controller.javaClass.getDeclaredMethod("receive", SharedSessionEvent::class.java, Continuation::class.java)
            method.isAccessible = true
            try {
                method.invoke(controller, SharedSessionEvent.StateChanged(1, SharedSessionState.DISCONNECTED), continuation)
            } catch (failure: InvocationTargetException) {
                throw failure.targetException
            }
        }
    }

    private fun SshSessionController.callPrivate(name: String, parameter: Class<*>? = null, value: Any? = null) {
        try {
            if (parameter == null) {
                javaClass.getDeclaredMethod(name).apply { isAccessible = true }.invoke(this)
            } else {
                javaClass.getDeclaredMethod(name, parameter).apply { isAccessible = true }.invoke(this, value)
            }
        } catch (failure: InvocationTargetException) {
            throw failure.targetException
        }
    }

    private fun parkedController(
        transport: String = TransportKinds.SSH,
        tmux: String = TmuxModes.AUTOMATIC,
    ): SshSessionController =
        (unsafe.allocateInstance(SshSessionController::class.java) as SshSessionController).apply {
            // `connect` hands its intent to the native core from a child
            // coroutine this harness has no core for; that child's failure is
            // not what these tests read, so the scope absorbs it.
            val scope = CoroutineScope(SupervisorJob() + dispatcher + CoroutineExceptionHandler { _, _ -> })
            scopes += scope
            setPrivate("scope", scope)
            submissions[this] = 0
            val controller = this
            setPrivate("restore", object : SessionRestoreRepository by RecordingSessionRestoreRepository() {
                override suspend fun deleteForHost(hostId: String) {
                    submissions[controller] = submissions.getValue(controller) + 1
                }
            })
            setPrivate("tmuxTransportLock", Any())
            setPrivate("mutableState", MutableStateFlow<SshSessionUiState>(SshSessionUiState.Disconnected))
            setPrivate("mutableTmuxSnapshot", MutableStateFlow<SharedTmuxSnapshot?>(null))
            setPrivate("sessionId", UUID.randomUUID().toString())
            setPrivate("diagnostics", testDiagnosticLogStore())
            setPrivate("diagnosticTransport", "ssh_tmux")
            setPrivate("host", SavedHost(UUID.randomUUID().toString(), "fixture", "fixture.invalid", 22, "fixture", null, null,
                transportKind = transport, tmuxMode = tmux))
            setPrivate("closed", false)
            setPrivate("appForeground", true)
            setPrivate("presentationActive", false)
            setPrivate("hasConnectedTransport", true)
            setPrivate("attemptPasswords", ConcurrentHashMap<String, CharArray>())
            val route: suspend () -> List<SshRouteHop> = { emptyList() }
            setPrivate("loadConnectionRoute", route)
            val inputs = SessionReconnectInputs()
            setPrivate("reconnectInputs", MutableStateFlow(inputs))
            setPrivate("attemptReconnectInputs", inputs)
            setPrivate("retryMaxAttempts", { 5 })
            setPrivate("retryDelayMillis", { attempt: Int -> 250L shl (attempt - 1) })
        }

    private fun SshSessionController.scheduleReconnect(reason: String, networkOnly: Boolean = false) {
        SshSessionController::class.java.getDeclaredMethod("scheduleReconnect", String::class.java, java.lang.Boolean.TYPE)
            .apply { isAccessible = true }
            .invoke(this, reason, networkOnly)
    }

    private fun Any.privateValue(name: String): Any? =
        javaClass.getDeclaredField(name).apply { isAccessible = true }.get(this)

    private fun Any.setPrivate(name: String, value: Any?) {
        javaClass.getDeclaredField(name).apply { isAccessible = true }.set(this, value)
    }

    private companion object {
        val unsafe: sun.misc.Unsafe = sun.misc.Unsafe::class.java
            .getDeclaredField("theUnsafe").apply { isAccessible = true }.get(null) as sun.misc.Unsafe
    }
}
