package com.bambouville.tessera

import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.bambouville.tessera.data.AppPreferences
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.assertSame
import org.junit.Rule
import org.junit.Test

/** Exercises the production Compose routing effect without showing an OS prompt. */
class AgentNotificationPermissionInstrumentedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    class FixtureViewModel : ViewModel() {
        internal val permission = AgentNotificationPermissionRequestState(viewModelScope)
    }
    private val requestState: AgentNotificationPermissionRequestState
        get() = compose.runOnIdle { ViewModelProvider(compose.activity)[FixtureViewModel::class.java].permission }

    @Test fun agentsTabLaunchesOnceAfterPersistingTheReceipt() {
        assertSingleRequest(AgentNotificationPermissionTrigger.AgentsTab)
    }

    @Test fun firstAgentLaunchesOnceAfterPersistingTheReceipt() {
        assertSingleRequest(AgentNotificationPermissionTrigger.FirstAgent)
    }

    @Test fun previousDenialWithoutAReceiptNeverClaimsOrLaunches() {
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                preferences = AppPreferences(), permissionGranted = false, permissionPreviouslyDenied = true,
                appActive = true, blockingUIVisible = false, trigger = AgentNotificationPermissionTrigger.AgentsTab,
                claimAutoAsk = { error("a previous denial must not claim the receipt") },
                requestPermission = { error("a previous denial must not launch a prompt") },
                requestState = retainedRequest,
            )
        }
        compose.waitForIdle()
    }

    @Test fun explicitDenialThenAgentsVisitNeverLaunchesAnAutomaticRequest() {
        val preferences = mutableStateOf(AppPreferences())
        val blocked = mutableStateOf(true)
        val trigger = mutableStateOf(AgentNotificationPermissionTrigger.None)
        var explicitRequests = 0
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                preferences.value, permissionGranted = false, permissionPreviouslyDenied = false,
                appActive = true, blockingUIVisible = blocked.value, trigger = trigger.value,
                claimAutoAsk = { error("the explicit request already claimed the receipt") },
                requestPermission = { error("denying Settings must not be followed by an automatic prompt") },
                requestState = retainedRequest,
            )
        }
        compose.runOnIdle {
            runBlocking {
                requestAgentNotificationsExplicitly(
                    claimAutoAsk = { preferences.value = preferences.value.copy(agentNotificationPermissionAutoAsked = true); true },
                    requestPermission = { assertTrue(preferences.value.agentNotificationPermissionAutoAsked); explicitRequests += 1 },
                )
            }
            // The explicit request was denied. Leave permission ungranted,
            // then dismiss Settings and open the root agents destination.
            blocked.value = false
            trigger.value = AgentNotificationPermissionTrigger.AgentsTab
        }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(1, explicitRequests) }
    }

    private fun assertSingleRequest(initialTrigger: AgentNotificationPermissionTrigger) {
        val trigger = mutableStateOf(initialTrigger)
        val blocked = mutableStateOf(false)
        var claims = 0
        var requests = 0
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                AppPreferences(), permissionGranted = false, permissionPreviouslyDenied = false, appActive = true,
                blockingUIVisible = blocked.value, trigger = trigger.value,
                claimAutoAsk = { claims += 1; true },
                requestPermission = { assertEquals(1, claims); requests += 1 },
                requestState = retainedRequest,
            )
        }
        compose.waitUntil { requests == 1 }
        compose.runOnIdle {
            trigger.value = AgentNotificationPermissionTrigger.None
            blocked.value = true
        }
        compose.runOnIdle {
            trigger.value = AgentNotificationPermissionTrigger.AgentsTab
            blocked.value = false
        }
        compose.runOnIdle { assertEquals(1, requests); assertEquals(1, claims) }
    }

    @Test fun disappearingDiscoveryWaitsForForegroundAndOnboardingOrSheetDismissal() {
        val trigger = mutableStateOf(AgentNotificationPermissionTrigger.FirstAgent)
        val active = mutableStateOf(false)
        val blocked = mutableStateOf(true)
        var claims = 0
        var requests = 0
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                AppPreferences(), false, false, active.value, blocked.value, trigger.value,
                claimAutoAsk = { claims += 1; true }, requestPermission = { requests += 1 },
                requestState = retainedRequest,
            )
        }
        compose.runOnIdle {
            assertEquals(0, claims)
            trigger.value = AgentNotificationPermissionTrigger.None
            active.value = true
        }
        compose.runOnIdle { assertEquals(0, claims); blocked.value = false }
        compose.waitUntil { requests == 1 }
        compose.runOnIdle { assertEquals(1, claims) }
    }

    @Test fun loadedStoredOffNeverClaimsOrLaunches() {
        val preferences = mutableStateOf<AppPreferences?>(null)
        var claims = 0
        var requests = 0
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                preferences.value, false, false, true, false, AgentNotificationPermissionTrigger.AgentsTab,
                claimAutoAsk = { claims += 1; true }, requestPermission = { requests += 1 },
                requestState = retainedRequest,
            )
        }
        compose.runOnIdle {
            assertEquals(0, claims)
            preferences.value = AppPreferences(agentCenterNotificationsEnabled = false)
        }
        compose.runOnIdle { assertEquals(0, claims); assertEquals(0, requests) }
    }

    @Test fun grantedPermissionAndAnExistingReceiptNeverLaunch() {
        val granted = mutableStateOf(true)
        val asked = mutableStateOf(false)
        var claims = 0
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                AppPreferences(agentNotificationPermissionAutoAsked = asked.value), granted.value, false, true, false,
                AgentNotificationPermissionTrigger.FirstAgent,
                claimAutoAsk = { claims += 1; true }, requestPermission = { error("unexpected permission request") },
                requestState = retainedRequest,
            )
        }
        compose.runOnIdle { assertEquals(0, claims); granted.value = false; asked.value = true }
        compose.runOnIdle { assertEquals(0, claims) }
    }

    @Test fun activityRecreationDuringPersistenceKeepsThePendingRequest() {
        val preferences = mutableStateOf(AppPreferences())
        val retainedRequest = requestState
        val persisted = CompletableDeferred<Boolean>()
        var claimStarted = false
        var claims = 0
        var requests = 0
        fun mount() {
            compose.activityRule.scenario.onActivity { activity ->
                val retained = ViewModelProvider(activity)[FixtureViewModel::class.java].permission
                assertSame(retainedRequest, retained)
                activity.setContent {
                    AgentNotificationPermissionEffect(
                        preferences.value, false, false, true, false, AgentNotificationPermissionTrigger.FirstAgent,
                        claimAutoAsk = {
                            claims += 1
                            claimStarted = true
                            persisted.await().also { preferences.value = AppPreferences(agentNotificationPermissionAutoAsked = true) }
                        },
                        requestPermission = { requests += 1 }, requestState = retained,
                    )
                }
            }
        }
        mount()
        compose.waitUntil { claimStarted }
        compose.activityRule.scenario.recreate()
        mount()
        compose.runOnIdle { assertEquals(0, requests); persisted.complete(true) }
        compose.waitUntil { requests == 1 }
        compose.runOnIdle { assertEquals(1, claims) }
    }

    @Test fun blockerArrivingDuringPersistenceDefersTheReservedRequest() {
        val blocked = mutableStateOf(false)
        val persisted = CompletableDeferred<Boolean>()
        var claimStarted = false
        var requests = 0
        val retainedRequest = requestState
        compose.setContent {
            AgentNotificationPermissionEffect(
                AppPreferences(), false, false, true, blocked.value, AgentNotificationPermissionTrigger.FirstAgent,
                claimAutoAsk = { claimStarted = true; persisted.await() },
                requestPermission = { assertTrue(persisted.isCompleted); requests += 1 },
                requestState = retainedRequest,
            )
        }
        compose.waitUntil { claimStarted }
        compose.runOnIdle { blocked.value = true }
        compose.runOnIdle { persisted.complete(true) }
        compose.runOnIdle { assertEquals(0, requests); blocked.value = false }
        compose.waitUntil { requests == 1 }
    }
}
