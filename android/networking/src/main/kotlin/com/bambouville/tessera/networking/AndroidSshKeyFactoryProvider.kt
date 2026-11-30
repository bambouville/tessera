package com.bambouville.tessera.networking

import java.security.Key
import java.security.KeyFactory
import java.security.KeyFactorySpi
import java.security.PrivateKey
import java.security.Provider
import java.security.PublicKey
import java.security.Security
import java.security.spec.KeySpec
import java.security.spec.PKCS8EncodedKeySpec
import org.conscrypt.Conscrypt

/**
 * Narrow Android JCA adapter for SSHJ host-key parsing.
 *
 * AndroidKeyStore advertises Ed25519 KeyFactory support but intentionally rejects imported
 * X.509 public keys. This provider owns only SSHJ's Ed25519 names and delegates imported
 * public-key work to Conscrypt. It does not implement cryptography or intercept Keystore
 * signatures. NIST ECDSA keys need no alias: since 0.41 SSHJ asks for the standard `EC`
 * factory, which Android's own providers import.
 */
internal object AndroidSshKeyFactoryProvider {
    const val NAME = "TesseraSshKeyFactory"
    private val importProvider: Provider by lazy { Conscrypt.newProvider() }

    @Synchronized
    fun install() {
        if (Security.getProvider(NAME) != null) return
        check(Security.insertProviderAt(TesseraSshProvider(), 1) > 0) {
            "failed to install Android SSH key-factory aliases"
        }
    }

    fun importedKeys(): Provider = importProvider
}

@Suppress("DEPRECATION")
private class TesseraSshProvider : Provider(
    AndroidSshKeyFactoryProvider.NAME,
    1.0,
    "Android-safe imported SSH host-key factories",
) {
    init {
        // Each service constructs its SPI directly. Registered by class name instead, the
        // SPIs are only ever created by reflection, which R8 cannot see: release builds
        // emptied them into abstract shells, JCA skipped this provider, and host-key
        // parsing fell through to AndroidKeyStore's factory, which refuses imported keys.
        putService(KeyFactoryService(this, "Ed25519") { AndroidEd25519KeyFactorySpi() })
        putService(KeyFactoryService(this, "EdDSA") { AndroidEd25519KeyFactorySpi() })
    }
}

private class KeyFactoryService(
    provider: Provider,
    algorithm: String,
    private val create: () -> KeyFactorySpi,
) : Provider.Service(provider, "KeyFactory", algorithm, KeyFactorySpi::class.java.name, null, null) {
    override fun newInstance(constructorParameter: Any?): Any = create()
}

class AndroidEd25519KeyFactorySpi : KeyFactorySpi() {
    private val delegate: KeyFactory by lazy {
        KeyFactory.getInstance("Ed25519", AndroidSshKeyFactoryProvider.importedKeys())
    }

    override fun engineGeneratePublic(keySpec: KeySpec): PublicKey =
        SshEd25519PublicKey(delegate.generatePublic(keySpec))

    override fun engineGeneratePrivate(keySpec: KeySpec): PrivateKey =
        delegate.generatePrivate(Ed25519Pkcs8.compatible(keySpec))

    override fun <T : KeySpec> engineGetKeySpec(key: Key, keySpec: Class<T>): T =
        delegate.getKeySpec(SshEd25519PublicKey.unwrap(key), keySpec)

    override fun engineTranslateKey(key: Key): Key = delegate.translateKey(SshEd25519PublicKey.unwrap(key))
}

/**
 * Conscrypt's Ed25519 public key names its algorithm by OID ("1.3.101.112"). SSHJ classifies
 * keys by name ("Ed25519" or "EdDSA"), so it found no key type for it: public-key
 * authentication failed before sending a request ("Exhausted available authentication
 * methods", peer r8 on Android), and host keys needed their own path. This key carries the
 * standard name and Conscrypt's own X.509 encoding; [unwrap] gives Conscrypt its key back.
 */
class SshEd25519PublicKey(val key: PublicKey) : PublicKey {
    override fun getAlgorithm(): String = "Ed25519"
    override fun getFormat(): String? = key.format
    override fun getEncoded(): ByteArray? = key.encoded
    override fun equals(other: Any?): Boolean = other is SshEd25519PublicKey && key == other.key
    override fun hashCode(): Int = key.hashCode()

    companion object {
        private const val serialVersionUID = 1L
        fun unwrap(key: Key): Key = (key as? SshEd25519PublicKey)?.key ?: key
    }
}

/**
 * SSHJ 0.41 wraps an OpenSSH Ed25519 seed as a version 1 PKCS#8 key with no public key.
 * BoringSSL, behind Conscrypt, parses only version 0, so every OpenSSH Ed25519 private
 * key failed to parse (the Android fixture launch's "InvalidKeySpecException >
 * ParsingException"). Version 0 is the same structure in the RFC 8410 form every parser
 * takes.
 */
internal object Ed25519Pkcs8 {
    private val sshjHeader = byteArrayOf(
        0x30, 0x2e, 0x02, 0x01, 0x01, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
    )
    private const val VERSION_OFFSET = 4

    fun compatible(spec: KeySpec): KeySpec {
        if (spec !is PKCS8EncodedKeySpec) return spec
        val encoded = spec.encoded
        try {
            if (encoded.size != sshjHeader.size + 32 || !encoded.copyOfRange(0, sshjHeader.size).contentEquals(sshjHeader)) return spec
            encoded[VERSION_OFFSET] = 0
            return PKCS8EncodedKeySpec(encoded)
        } finally {
            encoded.fill(0)
        }
    }
}
