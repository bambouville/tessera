package com.bambouville.tessera.feature.agentcenter

import org.junit.Assert.assertNull
import org.junit.Assert.assertEquals
import org.junit.Test
import com.bambouville.tessera.agent.platform.AgentEndpointBinding
import com.bambouville.tessera.agent.platform.AgentEndpointTransport
import com.bambouville.tessera.agent.platform.AgentSessionKey

class AgentNotificationContractTest {
    @Test fun eachKindUsesOnlyItsOwnPreferenceAndTheMaster() {
        for (mask in 0 until 16) {
            val preferences = com.bambouville.tessera.data.AppPreferences(
                agentCenterNotificationsEnabled = mask and 1 != 0,
                agentCenterNotifyInputEnabled = mask and 2 != 0,
                agentCenterNotifyFinishedEnabled = mask and 4 != 0,
                agentCenterNotifyFailedEnabled = mask and 8 != 0,
            )
            for ((reason, bit) in listOf("input" to 2, "finished" to 4, "failed" to 8)) {
                assertEquals("mask=$mask reason=$reason", mask and 1 != 0 && mask and bit != 0,
                    AndroidAgentAttentionNotifier.deliveryAllowed(preferences,
                        if (reason == "input") "needsYou" else "unreadCompletion", reason))
            }
            assertEquals(false, AndroidAgentAttentionNotifier.deliveryAllowed(preferences, "none", "failed"))
        }
    }

    @Test fun deniedPermissionSkipsEverySnapshotWithoutConsumingTheEpoch() {
        repeat(3) {
            assertEquals(false, AndroidAgentAttentionNotifier.shouldAttemptDelivery(
                permissionGranted = false, delivered = false, inFlight = false))
        }
        assertEquals(true, AndroidAgentAttentionNotifier.shouldAttemptDelivery(true, false, false))
        assertEquals(false, AndroidAgentAttentionNotifier.shouldAttemptDelivery(true, true, false))
        assertEquals(false, AndroidAgentAttentionNotifier.shouldAttemptDelivery(true, false, true))
    }

    @Test fun suppressionWithdrawsOnlyTheCurrentGeneration() {
        assertEquals(true, AndroidAgentAttentionNotifier.shouldWithdraw(4L, 4L))
        assertEquals(false, AndroidAgentAttentionNotifier.shouldWithdraw(5L, 4L))
        assertEquals(false, AndroidAgentAttentionNotifier.shouldWithdraw(null, 4L))
        val suppressed = com.bambouville.tessera.data.AppPreferences(agentCenterNotifyFailedEnabled = false)
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryAllowed(suppressed, "unreadCompletion", "failed"))
        assertEquals(true, AndroidAgentAttentionNotifier.deliveryAllowed(
            suppressed.copy(agentCenterNotifyFailedEnabled = true), "unreadCompletion", "failed"))
    }

    @Test fun postingFenceRejectsEveryConcurrentInvalidation() {
        assertEquals(true, AndroidAgentAttentionNotifier.deliveryFenceMatches(true, 1, 1, 4, 4, 2, 2))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryFenceMatches(false, 1, 1, 4, 4, 2, 2))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryFenceMatches(true, 1, 2, 4, 4, 2, 2))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryFenceMatches(true, 1, 1, 4, 5, 2, 2))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryFenceMatches(true, 1, 1, 4, null, 2, 2))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryFenceMatches(true, 1, 1, 4, 4, 2, 3))
    }

    @Test fun resetAcceptsLowerGenerationsAndRejectsDelayedOldRuntimeWork() {
        val generations = AgentNotificationGenerations()
        val old = generations.current()
        assertEquals(80L, generations.observe(old, "thread", 80))
        generations.reset()
        val current = generations.current()
        assertEquals(3L, generations.observe(current, "thread", 3))
        assertNull(generations.observe(old, "thread", 81))
        assertEquals(3L, generations.latest("thread"))
    }

    @Test fun distinctCompletionOutcomesDeliverWithinOneAttentionEpoch() {
        val detail = AgentThreadDetail(
            AgentThreadRow("thread", "Title", "Claude", null, null, "idle", "unreadCompletion", "", null, false, false, false, false),
            emptyList(), emptyList(), emptyList(), null, false, attentionEpoch = 8, deliveryGeneration = 9,
            unreadCompletionKey = "c1:A",
        )
        val success = detail.attentionDeliveryKey()
        val failure = detail.copy(unreadCompletionKey = "f1:B", attentionReason = "failed")
        org.junit.Assert.assertNotEquals(success, failure.attentionDeliveryKey())
        assertEquals(failure.attentionDeliveryKey(), failure.copy(deliveryGeneration = 43).attentionDeliveryKey())
    }

    @Test fun malformedTokensFailClosed() {
        assertNull(runCatching { AgentNotificationRoute("not allowed", 1) }.getOrNull())
        assertNull(runCatching { AgentNotificationRoute("a".repeat(16), 0) }.getOrNull())
    }

    @Test fun genericNotificationCopyRemainsUnchanged() {
        assertEquals("Open Tessera to review.", AndroidAgentAttentionNotifier.CONTENT_FREE_BODY)
        assertEquals(R.string.agent_notification_needs_input, AndroidAgentAttentionNotifier.titleResource("input"))
        assertEquals(R.string.agent_notification_finished, AndroidAgentAttentionNotifier.titleResource("finished"))
        assertEquals(R.string.agent_notification_failed, AndroidAgentAttentionNotifier.titleResource("failed"))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryAllowed(false, "needsYou"))
        assertEquals(true, AndroidAgentAttentionNotifier.deliveryAllowed(true, "needsYou"))
        assertEquals(false, AndroidAgentAttentionNotifier.deliveryAllowed(true, "working"))
    }

    @Test fun routeRequiresTheCurrentLiveCarrierGeneration() {
        val live = listOf(AgentEndpointBinding(
            key = AgentSessionKey("live-1", 9), hostID = "fixture-host", transport = AgentEndpointTransport.SSH_TMUX,
        ))

        assertEquals(true, AgentNotificationContract.routeMatchesLiveCarrier("fixture-host:claude:thread", 9, live))
        assertEquals(false, AgentNotificationContract.routeMatchesLiveCarrier("fixture-host:claude:thread", 8, live))
        assertEquals(false, AgentNotificationContract.routeMatchesLiveCarrier("other-host:claude:thread", 9, live))
    }
}
