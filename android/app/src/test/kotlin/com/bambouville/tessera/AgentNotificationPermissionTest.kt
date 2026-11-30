package com.bambouville.tessera

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlinx.coroutines.runBlocking

class AgentNotificationPermissionTest {
    @Test fun everyGateMustAllowAnAutomaticRequest() {
        for (mask in 0 until 128) for (trigger in AgentNotificationPermissionTrigger.entries) {
            val actual = shouldAutomaticallyAskAgentNotifications(
                enabled = mask and 1 != 0,
                notificationsEnabled = mask and 2 != 0,
                permissionGranted = mask and 4 != 0,
                permissionPreviouslyDenied = mask and 64 != 0,
                alreadyAutoAsked = mask and 8 != 0,
                appActive = mask and 16 != 0,
                blockingUIVisible = mask and 32 != 0,
                trigger = trigger,
            )
            assertEquals("mask=$mask trigger=$trigger", mask == 19 && trigger != AgentNotificationPermissionTrigger.None, actual)
        }
    }

    @Test fun agentsTabAndFirstAgentEachAskOnceEvenIfTheOsRemainsUndecided() {
        for (trigger in listOf(AgentNotificationPermissionTrigger.AgentsTab, AgentNotificationPermissionTrigger.FirstAgent)) {
            assertTrue(shouldAsk(trigger = trigger))
            assertFalse(shouldAsk(trigger = trigger, alreadyAsked = true))
        }
    }

    @Test fun storedOffNeverAsksForEitherTrigger() {
        for (trigger in AgentNotificationPermissionTrigger.entries) {
            assertFalse(shouldAutomaticallyAskAgentNotifications(true, false, false, false, false, true, false, trigger))
            assertFalse(shouldAutomaticallyAskAgentNotifications(false, true, false, false, false, true, false, trigger))
        }
    }

    @Test fun denialFromAnEarlierVersionNeverAutomaticallyAsks() {
        for (trigger in listOf(AgentNotificationPermissionTrigger.AgentsTab, AgentNotificationPermissionTrigger.FirstAgent)) {
            assertFalse(shouldAsk(trigger = trigger, previouslyDenied = true))
        }
    }

    @Test fun explicitDenialThenAgentsVisitNeverAutomaticallyAsksEvenWithoutRationale() = runBlocking {
        var receipt = false
        var requests = 0
        requestAgentNotificationsExplicitly(
            claimAutoAsk = { assertEquals(0, requests); receipt = true; true },
            requestPermission = { assertTrue(receipt); requests += 1 },
        )
        // Denial leaves permission ungranted. Even if Android no longer reports
        // rationale, the explicit request's receipt prevents a second dialog.
        assertFalse(shouldAsk(trigger = AgentNotificationPermissionTrigger.AgentsTab, alreadyAsked = receipt))
        assertFalse(shouldAsk(trigger = AgentNotificationPermissionTrigger.FirstAgent, alreadyAsked = receipt))
        assertEquals(1, requests)
        // An existing receipt must never disable an explicit Settings retry.
        requestAgentNotificationsExplicitly(claimAutoAsk = { false }, requestPermission = { requests += 1 })
        assertEquals(2, requests)
    }

    private fun shouldAsk(
        trigger: AgentNotificationPermissionTrigger,
        alreadyAsked: Boolean = false,
        previouslyDenied: Boolean = false,
    ) = shouldAutomaticallyAskAgentNotifications(
        enabled = true,
        notificationsEnabled = true,
        permissionGranted = false,
        permissionPreviouslyDenied = previouslyDenied,
        alreadyAutoAsked = alreadyAsked,
        appActive = true,
        blockingUIVisible = false,
        trigger = trigger,
    )
}
