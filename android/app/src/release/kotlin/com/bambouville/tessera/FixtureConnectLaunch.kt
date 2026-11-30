package com.bambouville.tessera

import android.content.Context
import android.content.Intent
import com.bambouville.tessera.data.HostRepository
import com.bambouville.tessera.data.IdentityRepository
import com.bambouville.tessera.data.KnownHostsRepository
import com.bambouville.tessera.data.SavedHost
import kotlinx.coroutines.flow.MutableStateFlow

/** Release ignores the launch extra and has no parser, seeding or trust override. */
internal object FixtureConnectLaunch {
    val pending = MutableStateFlow<String?>(null)
    fun initialize(context: Context) = Unit
    fun accept(intent: Intent?) = Unit
    fun knownHosts(delegate: KnownHostsRepository) = delegate
    suspend fun connect(request: String, hosts: HostRepository, identities: IdentityRepository, open: suspend (SavedHost) -> Boolean) = Unit
}
