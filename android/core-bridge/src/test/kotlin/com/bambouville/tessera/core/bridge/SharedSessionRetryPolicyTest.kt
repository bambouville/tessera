package com.bambouville.tessera.core.bridge

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SharedSessionRetryPolicyTest {
    @Test fun networkWakeClassificationUsesTheSharedPolicyIndependentlyOfLadderAdmission() {
        val code = "ssh_connection_failed"
        for (detail in listOf("connect failed: ENETUNREACH", "EHOSTUNREACH", "host unreachable", "Connection reset")) {
            val arguments = mapOf("detail" to detail)
            assertTrue(SharedSessionPolicy.isNetworkFailure(code, arguments))
            assertFalse(SharedSessionPolicy.shouldRetry(false, false, false, code, arguments))
        }
        assertFalse(SharedSessionPolicy.isNetworkFailure(code, mapOf("detail" to "permission denied")))
    }
}
