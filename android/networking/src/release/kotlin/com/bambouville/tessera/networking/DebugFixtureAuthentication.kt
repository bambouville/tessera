package com.bambouville.tessera.networking

import net.schmizz.sshj.SSHClient

/** Release has no fixture credential reader or authentication implementation. */
object DebugFixtureAuthentication {
    fun hasCredential(hostId: String): Boolean = false
    fun authenticate(client: SSHClient, hop: SshRouteHop): Boolean = false
}
