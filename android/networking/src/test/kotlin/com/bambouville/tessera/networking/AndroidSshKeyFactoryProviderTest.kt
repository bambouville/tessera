package com.bambouville.tessera.networking

import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.Security
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import java.security.PublicKey
import net.schmizz.sshj.common.Buffer
import net.schmizz.sshj.common.ECDSACurve
import net.schmizz.sshj.common.ECDSAKeyFactory
import net.schmizz.sshj.common.KeyType
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

/**
 * SSHJ looks up host-key factories by algorithm name alone, so these aliases must
 * resolve to Tessera's provider. When its services could not be instantiated (R8
 * stripped SPIs registered by class name), JCA silently moved on to AndroidKeyStore.
 */
class AndroidSshKeyFactoryProviderTest {
    @After
    fun removeProvider() {
        Security.removeProvider(AndroidSshKeyFactoryProvider.NAME)
    }

    @Test
    fun everyAliasResolvesToTesserasProvider() {
        AndroidSshKeyFactoryProvider.install()

        for (algorithm in listOf("Ed25519", "EdDSA")) {
            assertEquals(algorithm, AndroidSshKeyFactoryProvider.NAME, KeyFactory.getInstance(algorithm).provider.name)
        }
    }

    /**
     * SSHJ 0.40 rebuilt NIST host keys through a non-standard `ECDSA` factory, which only
     * Tessera's provider offered; 0.41 asks for the standard `EC` one, so there is no alias.
     */
    @Test
    fun sshjRebuildsANistHostKeyWithoutAnEcdsaAlias() {
        AndroidSshKeyFactoryProvider.install()
        val hostKey = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }
            .generateKeyPair().public as ECPublicKey

        val rebuilt = ECDSAKeyFactory.getPublicKey(hostKey.w, ECDSACurve.SECP256R1)

        assertEquals(hostKey, rebuilt)
    }

    /** SSHJ's version 1 Ed25519 PKCS#8 becomes version 0 with the same seed; nothing else changes. */
    @Test
    fun sshjsEd25519PrivateKeyBecomesVersionZero() {
        val header = byteArrayOf(0x30, 0x2e, 0x02, 0x01, 0x01, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20)
        val seed = ByteArray(32) { (it * 7 + 1).toByte() }
        val fixed = Ed25519Pkcs8.compatible(PKCS8EncodedKeySpec(header + seed)) as PKCS8EncodedKeySpec
        val expected = header.copyOf().also { it[4] = 0 } + seed
        assertArrayEquals(expected, fixed.encoded)

        // Version 0 already, another length, or another key type: left alone.
        val zero = PKCS8EncodedKeySpec(expected)
        assertSame(zero, Ed25519Pkcs8.compatible(zero))
        val longer = PKCS8EncodedKeySpec(header + seed + byteArrayOf(0))
        assertSame(longer, Ed25519Pkcs8.compatible(longer))
        val x509 = X509EncodedKeySpec(byteArrayOf(0x30, 0x2a))
        assertSame(x509, Ed25519Pkcs8.compatible(x509))
    }

    /**
     * Conscrypt names an Ed25519 key by its OID, which SSHJ can't classify: public-key
     * authentication then failed before sending a request (peer r8, Android). The wrapper
     * carries the standard name and the same encoding, so SSHJ sends an ssh-ed25519 key.
     */
    @Test
    fun anEd25519KeyNamedByOidAuthenticatesAsSshEd25519() {
        val standard = KeyPairGenerator.getInstance("Ed25519").generateKeyPair().public
        val conscryptLike = object : PublicKey {
            override fun getAlgorithm() = "1.3.101.112"
            override fun getFormat() = "X.509"
            override fun getEncoded(): ByteArray = standard.encoded
        }
        assertEquals("SSHJ alone can't classify it", KeyType.UNKNOWN, KeyType.fromKey(conscryptLike))

        val wrapped = SshEd25519PublicKey(conscryptLike)
        assertEquals(KeyType.ED25519, KeyType.fromKey(wrapped))
        val raw = standard.encoded.copyOfRange(standard.encoded.size - 32, standard.encoded.size)
        val expected = Buffer.PlainBuffer().putString("ssh-ed25519").putBytes(raw).compactData
        assertArrayEquals(expected, Buffer.PlainBuffer().putPublicKey(wrapped).compactData)
        assertSame(conscryptLike, SshEd25519PublicKey.unwrap(wrapped))
        assertSame(standard, SshEd25519PublicKey.unwrap(standard))
    }

    @Test
    fun installingTwiceKeepsOneProvider() {
        AndroidSshKeyFactoryProvider.install()
        AndroidSshKeyFactoryProvider.install()

        assertEquals(1, Security.getProviders().count { it.name == AndroidSshKeyFactoryProvider.NAME })
    }
}
