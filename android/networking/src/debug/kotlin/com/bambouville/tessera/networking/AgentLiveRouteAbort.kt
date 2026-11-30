package com.bambouville.tessera.networking

/** Debug live-test deadlines must not wait on SSHJ's graceful-close locks. */
fun SshRouteOwner.abortLiveTestRoute() = abortAgentRoute()
