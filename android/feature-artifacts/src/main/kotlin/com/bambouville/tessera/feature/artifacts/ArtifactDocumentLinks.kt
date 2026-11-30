package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.SharedArtifactTab
import com.bambouville.tessera.core.bridge.SharedArtifacts
import com.bambouville.tessera.core.bridge.SharedArtifactsDocumentLink
import com.bambouville.tessera.core.bridge.SharedArtifactsTarget
import com.bambouville.tessera.design.ArtifactOpenOrigin
import com.bambouville.tessera.design.ArtifactOpenRequest

internal sealed interface ArtifactDocumentLinkRoute {
    /** A file replaces the document's tab; a web route opens separately. */
    data class Open(val request: ArtifactOpenRequest) : ArtifactDocumentLinkRoute
    /** The internet or a mail address: the device opens it. */
    data object External : ArtifactDocumentLinkRoute
    data object Refused : ArtifactDocumentLinkRoute
    data object Ignored : ArtifactDocumentLinkRoute
}

/**
 * A document's links are its host's, as a browser reads a link in a file it
 * shows: its paths replace the current tab; localhost and internet pages use
 * separate routes. Mail and telephone links go to the device. A link the shared
 * core cannot read opens nowhere.
 */
internal fun artifactDocumentLinkRoute(
    link: String,
    tab: SharedArtifactTab,
    home: String?,
    resolve: (String, String, String?) -> SharedArtifactsDocumentLink = SharedArtifacts::documentLink,
): ArtifactDocumentLinkRoute {
    val document = tab.target as? SharedArtifactsTarget.File ?: return ArtifactDocumentLinkRoute.Ignored
    val resolved = runCatching { resolve(link, document.path, home) }.getOrNull()
    if (resolved != null && link.substringBefore(':').lowercase() in setOf("http", "https") && !SharedArtifacts.webPolicy(link).valid) return ArtifactDocumentLinkRoute.Refused
    return when (resolved) {
        is SharedArtifactsDocumentLink.File -> ArtifactDocumentLinkRoute.Open(
            ArtifactOpenRequest.File(tab.hostId, resolved.path, ArtifactOpenOrigin.DocumentLink, tab.sessionHint),
        )
        is SharedArtifactsDocumentLink.Page -> ArtifactDocumentLinkRoute.Open(
            ArtifactOpenRequest.Page(tab.hostId, resolved.scheme, resolved.port, resolved.pathAndQuery, ArtifactOpenOrigin.DocumentLink, tab.sessionHint),
        )
        SharedArtifactsDocumentLink.External -> if (link.substringBefore(':').lowercase() in setOf("mailto", "tel")) ArtifactDocumentLinkRoute.External
            else if (link.substringBefore(':').lowercase() in setOf("http", "https") && SharedArtifacts.webPolicy(link).valid) ArtifactDocumentLinkRoute.Open(ArtifactOpenRequest.Web(tab.hostId, link, ArtifactOpenOrigin.DocumentLink, tab.sessionHint))
            else ArtifactDocumentLinkRoute.Refused
        SharedArtifactsDocumentLink.Ignored -> ArtifactDocumentLinkRoute.Ignored
        SharedArtifactsDocumentLink.Refused, null -> ArtifactDocumentLinkRoute.Refused
    }
}
