package com.bambouville.tessera.feature.agentcenter

import org.junit.Assert.*
import org.junit.Test

class DocumentReviewOutgoingTest {
    @Test fun observedAndAwaitingReceiptRequireExactOutgoingIdentity() {
        for(status in listOf("awaitingReceipt","observed")) {
            assertTrue(documentReviewOutgoingAccepted("lease-1",AgentOutgoingMessage("LEASE-1","pointer",status)))
            assertFalse(documentReviewOutgoingAccepted("other",AgentOutgoingMessage("lease-1","pointer",status)))
            assertFalse(documentReviewOutgoingAccepted(null,AgentOutgoingMessage("lease-1","pointer",status)))
        }
        for(status in listOf("sending","queueing","sentUnconfirmed","unconfirmed","queued"))
            assertFalse(documentReviewOutgoingAccepted("lease-1",AgentOutgoingMessage("lease-1","pointer",status)))
    }
}
