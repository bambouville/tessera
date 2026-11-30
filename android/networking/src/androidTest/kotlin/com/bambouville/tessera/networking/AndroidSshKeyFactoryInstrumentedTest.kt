package com.bambouville.tessera.networking

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.util.Base64
import net.schmizz.sshj.common.Buffer
import net.schmizz.sshj.common.Ed25519KeyFactory
import net.schmizz.sshj.common.KeyType
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * On ART with Conscrypt, the provider JVM unit tests can't load: SSHJ builds an OpenSSH
 * Ed25519 private key from its seed, and public-key authentication signs with it. Before
 * the PKCS#8 version fix, BoringSSL refused SSHJ's encoding, and the Android fixture launch
 * failed at "stage=credential cause=SSHRuntimeException>InvalidKeySpecException>...ParsingException".
 */
@RunWith(AndroidJUnit4::class)
class AndroidSshKeyFactoryInstrumentedTest {
    @Test
    fun anOpenSshEd25519SeedSignsThroughTheClientsKeyAlgorithm() {
        // The client's own configuration: creating it installs Tessera's provider, and its
        // ssh-ed25519 algorithm signs as user authentication does.
        val algorithm = SshjClientFactory { false }.create().use { client ->
            client.transport.config.keyAlgorithms.single { it.name == "ssh-ed25519" }.create()
        }
        val key = Ed25519KeyFactory.getPrivateKey(hex(RFC8032_TEST1_SECRET))

        val signature = algorithm.newSignature().run {
            initSign(key)
            update(ByteArray(0))
            sign()
        }

        // Ed25519 is deterministic: RFC 8032 test 1 proves the seed became the right key.
        assertArrayEquals(hex(RFC8032_TEST1_SIGNATURE), signature)
    }

    /**
     * The fixture path exactly (peer r8: "Exhausted available authentication methods"): an
     * OpenSSH key file through the client's loadKeys. SSHJ classifies the key by its public
     * key's name; Conscrypt's OID name made it UNKNOWN, so no request was ever sent.
     */
    @Test
    fun anOpenSshEd25519KeyFileAuthenticatesAsSshEd25519() {
        SshjClientFactory { false }.create().use { client ->
            val provider = client.loadKeys(openSshPem(hex(RFC8032_TEST1_SECRET), hex(RFC8032_TEST1_PUBLIC)), null, null)
            assertEquals(KeyType.ED25519, KeyType.fromKey(provider.public))
            // What publickey authentication sends: the key blob ...
            val blob = Buffer.PlainBuffer().putPublicKey(provider.public).compactData
            assertArrayEquals(Buffer.PlainBuffer().putString("ssh-ed25519").putBytes(hex(RFC8032_TEST1_PUBLIC)).compactData, blob)
            // ... and the signature of the client's own algorithm for that key type.
            val name = KeyType.fromKey(provider.public).toString()
            val algorithm = client.transport.config.keyAlgorithms.single { it.name == name }.create()
            val signature = algorithm.newSignature().run { initSign(provider.private); update(ByteArray(0)); sign() }
            assertArrayEquals(hex(RFC8032_TEST1_SIGNATURE), signature)
            // Host keys take the same path; Conscrypt verifies with its own key underneath.
            val wire = Buffer.PlainBuffer().putString("ssh-ed25519").putBytes(signature).compactData
            assertTrue(algorithm.newSignature().run { initVerify(provider.public); update(ByteArray(0)); verify(wire) })
        }
    }

    /** An unencrypted openssh-key-v1 file for an Ed25519 seed (PROTOCOL.key). */
    private fun openSshPem(seed: ByteArray, publicKey: ByteArray): String {
        fun u32(v: Int) = byteArrayOf((v ushr 24).toByte(), (v ushr 16).toByte(), (v ushr 8).toByte(), v.toByte())
        fun str(b: ByteArray) = u32(b.size) + b
        val type = "ssh-ed25519".encodeToByteArray()
        var secret = u32(0x5e55e2a) + u32(0x5e55e2a) + str(type) + str(publicKey) + str(seed + publicKey) + str("test".encodeToByteArray())
        var pad = 1
        while (secret.size % 8 != 0) secret += byteArrayOf((pad++).toByte())
        val body = "openssh-key-v1\u0000".encodeToByteArray() + str("none".encodeToByteArray()) + str("none".encodeToByteArray()) +
            str(ByteArray(0)) + u32(1) + str(str(type) + str(publicKey)) + str(secret)
        val lines = Base64.getEncoder().encodeToString(body).chunked(70).joinToString("\n")
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n$lines\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private fun hex(text: String) = ByteArray(text.length / 2) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    private companion object {
        const val RFC8032_TEST1_SECRET = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
        const val RFC8032_TEST1_PUBLIC = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
        const val RFC8032_TEST1_SIGNATURE =
            "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
    }
}
