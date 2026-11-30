package com.bambouville.tessera.feature.session

import com.bambouville.tessera.data.*
import com.bambouville.tessera.security.SSHAgentApprovalGate
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class SSHAgentAuthorityProjectionTest {
    private class Fixture {
        val jump = SavedHost("jump", "Jump", "jump.invalid", 22, "alice", null, "auth")
        val host = SavedHost("host", "Host", "host.invalid", 22, "alice", "jump", "auth", agentForwarding = true)
        var route = listOf(jump, host)
        var identities = listOf(
            SavedIdentity("auth", "Auth", CredentialKinds.ANDROID_KEYSTORE_P256, "auth-alias", true),
            SavedIdentity("key", "Signing", CredentialKinds.ANDROID_KEYSTORE_P256, "key-alias", true),
            SavedIdentity("other", "Other", CredentialKinds.ANDROID_KEYSTORE_P256, "other-alias", true),
        )
        var keys = identities.map { SSHAgentAuthorityKey(it.id, it.id.encodeToByteArray()) }
        var unrelatedHost = host.copy(id = "outside-route", agentForwarding = true)
        var readError = false
        var osHint = "linux" // This independently persisted presentation state is not authority.
        fun read() : List<List<String>>? {
            if (readError) error("Room read failed")
            return projectSSHAgentAuthority(route, identities, keys, "key")
        }
    }

    @Test fun unrelatedPresentationAndOtherKeyChangesKeepTicket() = runBlocking<Unit> {
        val fixture = Fixture()
        val gate = SSHAgentApprovalGate({4},{5000})
        val lease = requireNotNull(gate.reserve("owner"))
        val baseline = requireNotNull(fixture.read())
        gate.watch(lease, setOf("host"), setOf("key")) { fixture.read() == baseline }
        fixture.route = listOf(fixture.jump.copy(displayName = "renamed", notes = "new note", agentForwarding = true),
            fixture.host.copy(displayName = "renamed host", notes = "OS probe saved", envVars = "A=B"))
        fixture.identities = fixture.identities.map { if (it.id == "other") it.copy(agentForwarding = false, credentialReference = "rotated") else it.copy(displayName = "renamed key") }
        fixture.keys = fixture.keys.map { if (it.id == "other") SSHAgentAuthorityKey(it.id, byteArrayOf(9)) else it }
        fixture.unrelatedHost = fixture.unrelatedHost.copy(agentForwarding = false, hostname = "other.invalid")
        fixture.osHint = "darwin"
        gate.refreshAuthorities("owner")
        assertTrue(gate.isAuthorised(lease))
        gate.release(lease)
    }

    @Test fun oldSnapshotCannotTransmitAfterMutationBeforeWatchRegistration() = runBlocking<Unit> {
        for (replace in listOf(false, true)) {
            val fixture = Fixture()
            val frozen = requireNotNull(fixture.read())
            if (replace) fixture.keys = fixture.keys.map { if (it.id == "key") SSHAgentAuthorityKey(it.id, byteArrayOf(9)) else it }
            else fixture.identities = fixture.identities.map { if (it.id == "key") it.copy(agentForwarding = false) else it }
            val gate = SSHAgentApprovalGate({4},{5000})
            val lease = requireNotNull(gate.reserve("owner"))
            gate.watch(lease, setOf("host"), setOf("key")) { fixture.read() == frozen }
            gate.refreshAuthorities("owner")
            assertFalse(gate.transmit(lease, {}) { error("stale reply was transmitted") })
            gate.release(lease)
        }
    }

    @Test fun realAuthorityChangesAndReadErrorsRevokeTicket() = runBlocking<Unit> {
        val changes: List<Fixture.() -> Unit> = listOf(
            { route = route.dropLast(1) + host.copy(agentForwarding = false) },
            { identities = identities.map { if (it.id == "key") it.copy(agentForwarding = false) else it } },
            { identities = identities.filter { it.id != "key" }; keys = keys.filter { it.id != "key" } },
            { route = emptyList() },
            { route = listOf(host.copy(jumpHostId = null)) },
            { route = listOf(jump.copy(hostname = "changed.invalid"), host) },
            { identities = identities.map { if (it.id == "key") it.copy(credentialReference = "replacement") else it } },
            { identities = identities.map { if (it.id == "auth") it.copy(credentialReference = "replacement-auth") else it } },
            { keys = keys.map { if (it.id == "key") SSHAgentAuthorityKey(it.id, byteArrayOf(8)) else it } },
            { readError = true },
        )
        for ((index, change) in changes.withIndex()) {
            val fixture = Fixture()
            val gate = SSHAgentApprovalGate({4},{5000})
            val lease = requireNotNull(gate.reserve("owner"))
            val baseline = requireNotNull(fixture.read())
            gate.watch(lease, setOf("host"), setOf("key")) { fixture.read() == baseline }
            fixture.change()
            gate.refreshAuthorities("owner")
            assertFalse("change $index retained authority", gate.isAuthorised(lease))
            gate.release(lease)
        }
    }
}
