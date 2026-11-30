package com.bambouville.tessera.feature.session

import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.agent.platform.AndroidAgentSessionCoordinator
import com.bambouville.tessera.agent.platform.AgentSessionIntegrationCoordinator
import com.bambouville.tessera.agent.platform.LiveAgentSessionRegistry
import com.bambouville.tessera.data.HostDraft
import com.bambouville.tessera.data.HostRepository
import com.bambouville.tessera.data.HostTrustEvaluation
import com.bambouville.tessera.data.IdentityRepository
import com.bambouville.tessera.data.KnownHostsRepository
import com.bambouville.tessera.data.SavedHost
import com.bambouville.tessera.data.SavedIdentity
import com.bambouville.tessera.data.SavedKnownHost
import com.bambouville.tessera.data.SessionRestoreRecord
import com.bambouville.tessera.data.SessionRestoreRepository
import com.bambouville.tessera.data.TmuxModes
import com.bambouville.tessera.data.TransportKinds
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.feature.session.bell.AndroidBellController
import com.bambouville.tessera.feature.session.bell.BellPreferences
import com.bambouville.tessera.forwarding.AndroidPortForwardRuleStore
import com.bambouville.tessera.forwarding.PortForwardEndpoint
import com.bambouville.tessera.forwarding.PortForwardRule
import com.bambouville.tessera.networking.AndroidSshBackend
import com.bambouville.tessera.networking.SshAuthentication
import com.bambouville.tessera.networking.SshEndpoint
import com.bambouville.tessera.networking.SshHostKeyPolicy
import com.bambouville.tessera.networking.SshPasswordProvider
import com.bambouville.tessera.networking.SshRouteHop
import com.bambouville.tessera.networking.SshRouteOwner
import com.bambouville.tessera.networking.SshRouteRequest
import com.bambouville.tessera.security.AndroidKeystoreCredentialStore
import com.bambouville.tessera.terminal.TermuxTerminalSurface
import com.bambouville.tessera.terminal.hideSoftwareKeyboard
import java.util.Properties
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Real SSH, production chrome and window insets; never infers IME visibility from focus. */
@RunWith(AndroidJUnit4::class)
class SessionKeyboardProductionUiInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun closeSessionKeepsImeHidden() = liveCase(Scenario.Close)
    @Test fun shellExitHidesIme() = liveCase(Scenario.Exit)
    @Test fun forwardingPanelHidesAndRestoresIme() = liveCase(Scenario.Panel)
    @Test fun closeRepresentedPanelKeepsImeHidden() = liveCase(Scenario.RepresentedPanel)
    @Test fun representedPanelGivesTheKeyboardBackWhenItCloses() = liveCase(Scenario.RepresentedPanelThenTerminal)
    @Test fun tmuxSplitGridGivesThePaneItsKeyboardBack() = liveCase(Scenario.TmuxSplitGrid, TmuxModes.PINNED)

    private enum class Scenario { Close, Exit, Panel, RepresentedPanel, RepresentedPanelThenTerminal, TmuxSplitGrid }

    private fun liveCase(scenario: Scenario, tmuxMode: String = TmuxModes.OFF): Unit = runBlocking {
        val fixture = readFixture()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val token = "keyboard-" + UUID.randomUUID().toString().replace("-", "")
        val tmuxTarget = token.takeIf { tmuxMode != TmuxModes.OFF }
        val host = SavedHost(id = UUID.randomUUID().toString(), displayName = token,
            hostname = fixture.host, port = fixture.port, username = fixture.user, jumpHostId = null,
            identityId = null, transportKind = TransportKinds.SSH, tmuxMode = tmuxMode, tmuxTarget = tmuxTarget)
        val hosts = FixtureHosts(host)
        val identities = FixtureIdentities()
        val knownHosts = FixtureKnownHosts()
        val restore = FixtureRestore()
        val credentials = AndroidKeystoreCredentialStore()
        val sessions = LiveSessionStore.get()
        val registry = LiveAgentSessionRegistry()
        val coordinator = AndroidAgentSessionCoordinator(registry)
        val integration = AgentSessionIntegrationCoordinator(coordinator.directory, sessions.scope, coordinator)
        val bell = AndroidBellController(context)
        val rules = AndroidPortForwardRuleStore(context)
        val presented = mutableStateOf(true)
        val mounted = mutableStateOf(true)
        var controller: SshSessionController? = null
        var auth: kotlinx.coroutines.Job? = null
        var fixtureRoute: SshRouteOwner? = null
        var gridWidthDp = 0f
        var pageColor = Color.Unspecified
        fun ownController() = requireNotNull(controller)
        fun surface(): TermuxTerminalSurface {
            val field = SshSessionController::class.java.getDeclaredField("terminalSurface").apply { isAccessible = true }
            return field.get(ownController()) as? TermuxTerminalSurface ?: error("screen has no native surface")
        }
        @Suppress("UNCHECKED_CAST")
        fun paneSurfaces(): Map<Int, TermuxTerminalSurface> {
            val field = SshSessionController::class.java.getDeclaredField("paneSurfaces").apply { isAccessible = true }
            return field.get(ownController()) as Map<Int, TermuxTerminalSurface>
        }
        suspend fun exec(command: String): String {
            val output = requireNotNull(fixtureRoute).executeBoundedCommand(command)
            check(output.exitStatus == 0) { "owned tmux fixture command failed: ${output.standardError.take(300)}" }
            return output.standardOutput
        }
        fun imeBottomPixels(): Int = requireNotNull(ViewCompat.getRootWindowInsets(compose.activity.window.decorView))
            .getInsets(WindowInsetsCompat.Type.ime()).bottom
        suspend fun imeVisible() {
            await("actual IME visible") { onMain { imeBottomPixels() > 0 } }
        }
        suspend fun imeHiddenAndStable() {
            await("actual IME hidden") { onMain { imeBottomPixels() == 0 } }
            val until = SystemClock.uptimeMillis() + 1_500
            // Frames keep running so a composition that re-raises the IME can.
            while (SystemClock.uptimeMillis() < until) {
                assertEquals("IME returned after hide", 0, onMain { imeBottomPixels() })
                nextFrame()
            }
        }
        fun togglePanel() {
            if (compose.onAllNodesWithTag("session-forwarding-button").fetchSemanticsNodes().isNotEmpty()) {
                compose.onNodeWithTag("session-forwarding-button").performClick()
            } else {
                compose.onNodeWithTag("session-more").performClick()
                compose.onNodeWithTag("session-more-tunnels").performClick()
            }
        }
        fun closeSession() {
            if (compose.onAllNodesWithTag("session-disconnect").fetchSemanticsNodes().isNotEmpty()) {
                compose.onNodeWithTag("session-disconnect").performClick()
            } else if (compose.onAllNodesWithTag("session-more").fetchSemanticsNodes().isNotEmpty()) {
                compose.onNodeWithTag("session-more").performClick()
                compose.onNodeWithTag("session-more-disconnect").performClick()
            } else compose.onNodeWithContentDescription(context.getString(R.string.session_disconnect)).performClick()
        }
        try {
            // An owned, disabled rule exposes the production panel without opening a port.
            rules.replace(host.id, listOf(PortForwardRule(enabled = false, autoStart = false,
                bind = PortForwardEndpoint("127.0.0.1", 49151), target = PortForwardEndpoint("127.0.0.1", 22), label = token)))
            if (tmuxTarget != null) {
                fixtureRoute = AndroidSshBackend().openRoute(request = SshRouteRequest(hops = listOf(SshRouteHop(
                    id = token, endpoint = SshEndpoint(fixture.host, fixture.port), username = fixture.user,
                    authentication = SshAuthentication.Password))),
                    passwordProvider = SshPasswordProvider { fixture.password.toCharArray() },
                    hostKeyPolicy = SshHostKeyPolicy { true })
                exec("tmux new-session -d -s '$tmuxTarget' -x 160 -y 48")
            }
            onMain {
                if (scenario == Scenario.Panel) {
                    // The panel case reads the strip behind the navigation bar.
                    // Three-button navigation would tint it with a scrim; gesture
                    // navigation, where the black strip was seen, draws none.
                    val clear = android.graphics.Color.TRANSPARENT
                    compose.activity.enableEdgeToEdge(navigationBarStyle = SystemBarStyle.light(clear, clear))
                } else {
                    compose.activity.enableEdgeToEdge()
                }
                compose.activity.window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING)
            }
            compose.setContent {
                // The panel case checks the light page around the panel; dark's page is black.
                TesseraTheme(darkTheme = scenario != Scenario.Panel && isSystemInDarkTheme()) {
                    pageColor = LocalTesseraTokens.current.bg
                    if (scenario == Scenario.TmuxSplitGrid) {
                        gridWidthDp = LocalWindowInfo.current.containerSize.width / LocalDensity.current.density
                    }
                    Box(Modifier.fillMaxSize().background(LocalTesseraTokens.current.bg)) {
                        if (mounted.value) SshSessionScreen(host, hosts, identities, knownHosts, restore, credentials,
                            bell, BellPreferences(false, false, false), registry, integration, sessions,
                            modifier = Modifier.fillMaxSize().graphicsLayer { alpha = if (presented.value) 1f else 0f },
                            liveSessionId = host.id, isPresented = presented.value,
                            onStateChanged = { if (it == SshSessionUiState.Terminated) mounted.value = false },
                            onBack = { presented.value = false })
                    }
                }
            }
            await("screen-owned controller") { onMain { sessions.isLive(host.id) } }
            controller = onMain { sessions.controller(LiveSessionStore.ControllerKey(host.id, host.id, null, null)) {
                error("screen must create controller")
            } }
            auth = sessions.scope.launch {
                ownController().state.collect { state -> when (state) {
                    is SshSessionUiState.AwaitingCredential -> ownController().submitPassword(fixture.password)
                    is SshSessionUiState.AwaitingHostKey -> ownController().decideHostKey(true)
                    else -> Unit
                } }
            }
            onMain { ownController().connect() }
            await("SSH connected") { ownController().state.value == SshSessionUiState.Connected }
            await("terminal mounted") { onMain { surface().view.isAttachedToWindow } }
            compose.waitUntil(timeoutMillis = 5_000) {
                compose.onAllNodesWithTag("session-forwarding-button").fetchSemanticsNodes().size == 1 ||
                    compose.onAllNodesWithTag("session-more").fetchSemanticsNodes().size == 1
            }
            if (scenario != Scenario.TmuxSplitGrid) {
                // Only shell output is created remotely; closing this owned PTY cleans it up.
                onMain { surface().sendInput("printf '\\n%s%s\\n' 'ready-' '$token'\r".encodeToByteArray()) }
                await("owned shell ready") { onMain { surface().snapshotText()?.visibleText?.contains("ready-$token") == true } }
            }
            val keyboardSurface = if (scenario == Scenario.TmuxSplitGrid) {
                assertTrue("tmux pane grid requires a window >=700dp wide; run pixel_tablet in landscape", onMain { gridWidthDp >= 700f })
                assertFalse("tmux pane grid requires inline SSH, not a painted-whole window", ownController().tmuxWindowIsPaintedWhole.value)
                await("owned tmux session active window") {
                    ownController().tmuxSnapshot.value?.let { it.sessionName == tmuxTarget && it.activeWindowId != null } == true
                }
                val windowId = requireNotNull(ownController().tmuxSnapshot.value?.activeWindowId)
                exec("tmux split-window -h -t '=$tmuxTarget:@$windowId'")
                await("owned active window has an unzoomed split") {
                    ownController().tmuxSnapshot.value?.activeWindow?.let { it.id == windowId && it.panes.size >= 2 && !it.zoomed } == true
                }
                await("pane grid mounted with >=2 registered pane surfaces") { onMain {
                    paneSurfaces().size >= 2 && paneSurfaces().values.all { it.view.isAttachedToWindow } &&
                        !surface().view.isAttachedToWindow
                } }
                onMain { paneSurfaces().getValue(requireNotNull(ownController().tmuxSnapshot.value?.activePaneId)) }
            } else onMain { surface() }
            onMain { keyboardSurface.requestSoftwareKeyboard() }
            imeVisible()
            when (scenario) {
                Scenario.TmuxSplitGrid -> {
                    val paneId = requireNotNull(ownController().tmuxSnapshot.value?.activePaneId)
                    assertSame("active pane must own the initial keyboard", keyboardSurface.view, onMain { compose.activity.currentFocus })
                    togglePanel()
                    await("panel disposed the pane grid") { onMain {
                        paneSurfaces().isEmpty() && !keyboardSurface.view.isAttachedToWindow
                    } }
                    imeHiddenAndStable()
                    togglePanel()
                    await("input pane re-registered in the grid") { onMain {
                        paneSurfaces().size >= 2 && paneSurfaces()[paneId]?.view?.isAttachedToWindow == true
                    } }
                    val restoredPane = onMain { paneSurfaces().getValue(paneId) }
                    assertNotSame("panel must recreate the input pane surface", keyboardSurface, restoredPane)
                    imeVisible()
                    assertEquals("input pane must remain active", paneId, ownController().tmuxSnapshot.value?.activePaneId)
                    assertSame("restored keyboard must focus the active pane", restoredPane.view, onMain { compose.activity.currentFocus })
                    assertFalse("grid must not mount or focus the primary terminal", onMain {
                        surface().view.isAttachedToWindow || surface().view.hasFocus()
                    })
                    closeSession()
                    await("closed session screen disposed its pane grid") { onMain {
                        !mounted.value && paneSurfaces().isEmpty() && !restoredPane.view.isAttachedToWindow
                    } }
                }
                Scenario.Close -> closeSession()
                Scenario.Exit -> onMain { surface().sendInput("exit\r".encodeToByteArray()) }
                Scenario.Panel -> {
                    togglePanel()
                    await("panel detached terminal") { onMain { !surface().view.isAttachedToWindow } }
                    imeHiddenAndStable()
                    // The strip under the navigation bar is the session's own
                    // container, which the panel's inset padding leaves bare.
                    compose.waitForIdle()
                    val page = onMain { pageColor }
                    assertNotEquals("light page must differ from the terminal's black", Color.Black, page)
                    val window = compose.onRoot().captureToImage().asAndroidBitmap()
                    assertEquals("panel page colour must reach behind the navigation bar",
                        page.toArgb(), window.getPixel(window.width / 2, window.height - 1))
                    togglePanel()
                    await("terminal reattached") { onMain { surface().view.isAttachedToWindow } }
                    imeVisible()
                    closeSession()
                }
                Scenario.RepresentedPanel, Scenario.RepresentedPanelThenTerminal -> {
                    togglePanel()
                    await("panel detached terminal") { onMain { !surface().view.isAttachedToWindow } }
                    imeHiddenAndStable()
                    onMain { presented.value = false }
                    compose.waitForIdle()
                    delay(200)
                    onMain { presented.value = true }
                    compose.waitForIdle()
                    imeHiddenAndStable()
                    assertTrue("return must preserve the panel", onMain { !surface().view.isAttachedToWindow })
                    if (scenario == Scenario.RepresentedPanelThenTerminal) {
                        // The presentation's keyboard waited behind the panel.
                        togglePanel()
                        await("terminal reattached") { onMain { surface().view.isAttachedToWindow } }
                        imeVisible()
                    }
                    closeSession()
                }
            }
            await("session terminated") { ownController().state.value == SshSessionUiState.Terminated }
            await("session screen removed") { onMain { !mounted.value } }
            imeHiddenAndStable()
        } finally {
            withContext(NonCancellable) {
                // Keep cleanup independent so an assertion cannot leak this run's local rule or SSH route.
                try {
                    onMain { mounted.value = false; compose.activity.window.decorView.hideSoftwareKeyboard() }
                } finally {
                    try {
                        onMain { sessions.close(host.id) }
                    } finally {
                        try {
                            auth?.cancelAndJoin()
                            rules.delete(host.id)
                        } finally {
                            try {
                                integration.close()
                                coordinator.close()
                                bell.close()
                            } finally {
                                try {
                                    if (tmuxTarget != null && fixtureRoute != null) {
                                        exec("tmux kill-session -t '=$tmuxTarget' 2>/dev/null || true; " +
                                            "if tmux has-session -t '=$tmuxTarget' 2>/dev/null; then exit 1; fi")
                                    }
                                } finally {
                                    withContext(Dispatchers.IO) { fixtureRoute?.close() }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private suspend fun <T> onMain(block: () -> T): T = withContext(Dispatchers.Main.immediate) { block() }
    private suspend fun await(label: String, predicate: suspend () -> Boolean) {
        check(withTimeoutOrNull(30_000) { while (!predicate()) nextFrame(); true } == true) { "timed out: $label" }
    }
    /** The rule's clock only moves when the test synchronises; without a frame per poll nothing recomposes. */
    private suspend fun nextFrame() {
        compose.mainClock.advanceTimeByFrame()
        delay(40)
    }
    private fun shell(command: String): String = ParcelFileDescriptor.AutoCloseInputStream(
        InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command)).bufferedReader().use { it.readText() }
    private fun readFixture(): Fixture {
        val path = "/data/local/tmp/tessera-native-ssh-fixture.properties"
        assumeTrue("push the permissioned SSH fixture before these live cases", shell("ls $path").trim() == path)
        val properties = Properties().apply { load(shell("cat $path").reader()) }
        fun value(name: String) = requireNotNull(properties.getProperty(name)).also { require(it.isNotBlank()) }
        return Fixture(value("stableHost"), value("port").toInt(), value("user"),
            android.util.Base64.decode(value("passwordBase64"), android.util.Base64.DEFAULT).decodeToString())
    }
    private data class Fixture(val host: String, val port: Int, val user: String, val password: String)
    private class FixtureHosts(private val host: SavedHost) : HostRepository {
        private val values = MutableStateFlow(listOf(host))
        override val loadedHosts: StateFlow<List<SavedHost>?> = values
        override fun observeHosts(): Flow<List<SavedHost>> = values
        override suspend fun host(id: String): SavedHost? = host.takeIf { it.id == id }
        override suspend fun save(draft: HostDraft): SavedHost = error("no fixture persistence")
        override suspend fun delete(id: String) = false
        override suspend fun resolveRoute(hostId: String): List<SavedHost> = listOf(requireNotNull(host(hostId)))
    }
    private class FixtureIdentities : IdentityRepository {
        private val values = MutableStateFlow<List<SavedIdentity>>(emptyList())
        override val loadedIdentities: StateFlow<List<SavedIdentity>?> = values
        override fun observeIdentities(): Flow<List<SavedIdentity>> = values
        override suspend fun identity(id: String): SavedIdentity? = null
        override suspend fun save(displayName: String, credentialKind: String, credentialReference: String, id: String?): SavedIdentity = error("no fixture persistence")
        override suspend fun delete(id: String) = false
    }
    private class FixtureKnownHosts : KnownHostsRepository {
        private val values = MutableStateFlow<List<SavedKnownHost>>(emptyList())
        override val loadedKnownHosts: StateFlow<List<SavedKnownHost>?> = values
        override fun observeKnownHosts(): Flow<List<SavedKnownHost>> = values
        override suspend fun evaluate(hostname: String, port: Int, algorithm: String, canonicalKeyBlob: ByteArray): HostTrustEvaluation = HostTrustEvaluation.Trusted
        override suspend fun trust(hostname: String, port: Int, algorithm: String, canonicalKeyBlob: ByteArray) = Unit
        override suspend fun forget(hostname: String, port: Int) = false
    }
    private class FixtureRestore : SessionRestoreRepository {
        override fun observeRecords(): Flow<List<SessionRestoreRecord>> = MutableStateFlow(emptyList())
        override suspend fun records(): List<SessionRestoreRecord> = emptyList()
        override suspend fun record(sessionId: String): SessionRestoreRecord? = null
        override suspend fun save(record: SessionRestoreRecord) = Unit
        override suspend fun delete(sessionId: String) = Unit
        override suspend fun deleteForHost(hostId: String) = Unit
        override suspend fun deleteAll() = Unit
    }
}
