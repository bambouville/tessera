package com.bambouville.tessera

import java.util.Base64
import org.junit.Assert.*
import org.junit.Test

class FixtureConnectConfigurationTest {
    private fun encoded(json: String) = Base64.getEncoder().encodeToString(json.toByteArray(Charsets.UTF_8))

    @Test fun singleObjectDefaultsAndMissingOptionalFields() {
        val values = FixtureConnectConfiguration.decode(encoded("""{"name":"Fixture SSH","mode":"ssh","address":"fixture.invalid","user":"tester"}"""))
        assertEquals(1, values.size)
        val value = values.single()
        assertEquals(22, value.port)
        assertNull(value.password)
        assertNull(value.privateKeyPEM)
        assertNull(value.hostKeySHA256)
        assertNull(value.tmuxSessionName)
        assertNull(value.startDirectory)
        assertNull(value.connect)
        assertFalse(value.usesTmux)
        assertTrue(FixtureConnectConfiguration.shouldConnect(value, 0, values))
    }

    @Test fun arrayModesAndExplicitSelection() {
        val values = FixtureConnectConfiguration.decode(encoded("""[{"name":"A","mode":"ssh-tmux","address":"fixture.invalid","port":2222,"user":"tester","connect":false},{"name":"B","mode":"mosh-tmux","address":"fixture.invalid","user":"tester","connect":true,"tmuxSessionName":"fixture","startDirectory":"/tmp/fixture","password":"placeholder"},{"name":"C","mode":"mosh","address":"fixture.invalid","user":"tester"}]"""))
        assertEquals(3, values.size)
        assertEquals(2222, values[0].port)
        assertTrue(values[0].usesTmux)
        assertEquals("fixture", values[1].tmuxSessionName)
        assertEquals("/tmp/fixture", values[1].startDirectory)
        assertEquals("placeholder", values[1].password)
        assertFalse(values[2].usesTmux)
        assertEquals(listOf(false, true, false), values.mapIndexed { index, value ->
            FixtureConnectConfiguration.shouldConnect(value, index, values)
        })
    }

    @Test fun arrayWithoutFlagsConnectsOnlyFirst() {
        val values = FixtureConnectConfiguration.decode(encoded("""[{"name":"A","mode":"ssh","address":"fixture.invalid","user":"tester"},{"name":"B","mode":"mosh","address":"fixture.invalid","user":"tester"}]"""))
        assertEquals(2, values.size)
        assertEquals(listOf(true, false), values.mapIndexed { index, value ->
            FixtureConnectConfiguration.shouldConnect(value, index, values)
        })
    }

    @Test fun badBase64AndInvalidConfigurationAreIgnored() {
        assertTrue(FixtureConnectConfiguration.decode(null).isEmpty())
        assertTrue(FixtureConnectConfiguration.decode("not base64!%").isEmpty())
        val valid = encoded("""{"name":"Fixture","mode":"ssh","address":"fixture.invalid","user":"tester"}""")
        assertTrue(FixtureConnectConfiguration.decode(valid.take(8) + "%" + valid.drop(8)).isEmpty())
        assertTrue(FixtureConnectConfiguration.decode(encoded("{}" )).isEmpty())
        assertTrue(FixtureConnectConfiguration.decode(encoded("""{"name":"Bad","mode":"invalid","address":"fixture.invalid","user":"tester"}""")).isEmpty())
        assertTrue(FixtureConnectConfiguration.decode(encoded("""{"name":"Bad","mode":"ssh","address":"fixture.invalid","user":"tester","hostKeySHA256":"SHA256:bad"}""")).isEmpty())
    }

    @Test fun hostNamesAreCanonicalBeforeUpsertMatching() {
        val values = FixtureConnectConfiguration.decode(encoded("""{"name":"  Fixture SSH  ","mode":"ssh","address":"fixture.invalid","user":"tester","privateKeyPEM":"placeholder\nkey"}"""))
        assertEquals("Fixture SSH", values.single().name)
        assertEquals("placeholder\nkey", values.single().privateKeyPEM)
    }

    @Test fun fingerprintsAcceptOpenSshUnpaddedAndPaddedBase64() {
        val raw = "A".repeat(43)
        assertEquals(raw, FixtureConnectConfiguration.normalizedFingerprint("SHA256:$raw"))
        assertEquals(raw, FixtureConnectConfiguration.normalizedFingerprint("SHA256:$raw="))
        assertNull(FixtureConnectConfiguration.normalizedFingerprint(raw))
    }
}
