package com.bambouville.tessera.networking

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import net.schmizz.sshj.SSHClient
import org.json.JSONObject

/** Debug fixture credentials at rest use an app-private AES-GCM blob and a
 * non-exportable Android Keystore key. Room holds only an opaque identity reference.
 * Normal route acquisition still owns trust, sockets, tmux and mosh bootstrap. */
object DebugFixtureAuthentication {
    const val CREDENTIAL_KIND = "debug_fixture_import"
    private const val KEY_ALIAS = "tessera.debug.fixture.credentials"
    // Holds the preferences, not a Context, so the singleton keeps no Context alive.
    @Volatile private var store: SharedPreferences? = null

    fun initialize(context: Context) {
        store = context.applicationContext.getSharedPreferences("debug_fixture_credentials", Context.MODE_PRIVATE)
    }
    private fun preferences() = checkNotNull(store)

    @Synchronized
    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }

    /** Ciphertext snapshots let an unsuccessful metadata upsert restore prior material. */
    fun snapshot(hostId: String): String? = preferences().getString(hostId, null)

    fun restore(hostId: String, record: String?) {
        val editor = preferences().edit()
        if (record == null) editor.remove(hostId) else editor.putString(hostId, record)
        check(editor.commit())
    }

    @Synchronized
    fun save(hostId: String, password: String?, privateKeyPEM: String?) {
        if (privateKeyPEM == null && password == null) {
            check(preferences().edit().remove(hostId).commit())
            return
        }
        // Parse exactly as the normal SSHJ authentication will, without opening a socket.
        if (privateKeyPEM != null) {
            SshjClientFactory { false }.create().use { client ->
                checkNotNull(client.loadKeys(privateKeyPEM, null, null).public)
            }
        }
        val plain = JSONObject().apply {
            if (privateKeyPEM != null) put("privateKeyPEM", privateKeyPEM)
            else put("password", password)
        }.toString().toByteArray(Charsets.UTF_8)
        try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key())
            cipher.updateAAD(hostId.toByteArray(Charsets.UTF_8))
            val encrypted = cipher.doFinal(plain)
            val record = Base64.getEncoder().encodeToString(cipher.iv + encrypted)
            check(preferences().edit().putString(hostId, record).commit())
        } finally { plain.fill(0) }
    }

    fun hasCredential(hostId: String): Boolean = store?.contains(hostId) == true

    /** Called by every existing SSH route authenticator, including mosh's SSH side channel. */
    fun authenticate(client: SSHClient, hop: SshRouteHop): Boolean {
        val authentication = hop.authentication as? SshAuthentication.DebugFixtureCredential ?: return false
        if (authentication.reference != hop.id || !hasCredential(hop.id)) return false
        val record = Base64.getDecoder().decode(checkNotNull(preferences().getString(hop.id, null)))
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, record.copyOfRange(0, 12)))
        cipher.updateAAD(hop.id.toByteArray(Charsets.UTF_8))
        val plain = cipher.doFinal(record.copyOfRange(12, record.size))
        try {
            val credential = JSONObject(plain.toString(Charsets.UTF_8))
            if (credential.has("privateKeyPEM")) {
                client.authPublickey(hop.username, client.loadKeys(credential.getString("privateKeyPEM"), null, null))
            } else {
                val password = credential.getString("password").toCharArray()
                try { client.authPassword(hop.username, password) } finally { password.fill('\u0000') }
            }
        } finally { plain.fill(0) }
        return true
    }
}
