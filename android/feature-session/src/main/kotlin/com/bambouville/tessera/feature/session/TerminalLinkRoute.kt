package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.SharedArtifacts
import com.bambouville.tessera.core.bridge.SharedArtifactsLinkClass
import com.bambouville.tessera.design.ArtifactOpenOrigin
import com.bambouville.tessera.design.ArtifactOpenRequest
import com.bambouville.tessera.terminal.TerminalLinkDetector

internal sealed interface TerminalLinkRoute {
    data class Page(val request: ArtifactOpenRequest.Page) : TerminalLinkRoute
    data class Web(val request: ArtifactOpenRequest.Web) : TerminalLinkRoute
    data class External(val target: String) : TerminalLinkRoute
    data object Refused : TerminalLinkRoute
}

/** Same classifier and fallback as iOS ArtifactTerminalLinkRouting, with a web-only system allow-list. */
internal fun terminalLinkRoute(
    link: String,
    hostId: String,
    sessionHint: String?,
    openerAvailable: Boolean,
    classify: (String) -> SharedArtifactsLinkClass = SharedArtifacts::classifyLink,
): TerminalLinkRoute {
    val validated = TerminalLinkDetector.validate(link) ?: return TerminalLinkRoute.Refused
    return when (val classified = classify(validated.target)) {
        SharedArtifactsLinkClass.Refused -> TerminalLinkRoute.Refused
        is SharedArtifactsLinkClass.RemoteLoopback -> if (openerAvailable) {
            TerminalLinkRoute.Page(ArtifactOpenRequest.Page(
                hostId, classified.scheme, classified.port, classified.pathAndQuery,
                ArtifactOpenOrigin.TerminalLink, sessionHint,
            ))
        } else TerminalLinkRoute.External(validated.target)
        SharedArtifactsLinkClass.External -> if (openerAvailable) TerminalLinkRoute.Web(ArtifactOpenRequest.Web(hostId, validated.target, ArtifactOpenOrigin.TerminalLink, sessionHint)) else TerminalLinkRoute.External(validated.target)
        SharedArtifactsLinkClass.Unsupported -> TerminalLinkRoute.Refused
    }
}
