package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.SharedTmuxWindow

/**
 * Mirrors Swift TmuxWindowSnapshot.agentDisplayName beside displayName in
 * Packages/TmuxControl/Sources/TmuxControlCore/Snapshot.swift.
 * A chosen window name survives provider discovery; auto-named shells use the verified provider.
 */
internal fun SharedTmuxWindow.agentDisplayName(
    agentProvider: (paneId: Int) -> String? = { null },
): String {
    val activePane = panes.firstOrNull { it.id == activePaneId } ?: panes.firstOrNull { it.active }
    // A window name tmux derived from the pane title (a `#{pane_title}`
    // automatic-rename format) can carry the same graphics payload.
    val name = name?.trim()?.takeIf { it.isNotEmpty() && !isGraphicsControlPayload(it) }
    val command = activePane?.currentCommand?.trim()?.takeIf { it.isNotEmpty() }
    val provider = (activePaneId ?: activePane?.id)?.let(agentProvider)?.trim()?.takeIf { it.isNotEmpty() }
    return activePaneTitle?.trim()?.takeIf {
        !activePaneTitleIsDefault && it.isNotEmpty() && !isGraphicsControlPayload(it)
    }
        ?: name?.takeIf { it != command }
        ?: provider
        ?: name
        ?: "@$id"
}

/**
 * Mirrors Swift TmuxWindowSnapshot.isGraphicsControlPayload. tmux keeps an
 * APC string as the pane title, so a program probing for kitty graphics
 * (`ESC _ G i=31,s=1,v=1,a=q,t=d,f=24;AAAA ESC \`) would otherwise name the
 * tab `Gi=31,s=1,…;AAAA`: `G`, comma-separated one-letter keys with
 * alphanumeric values, then an optional base64 payload.
 */
internal fun isGraphicsControlPayload(title: String): Boolean {
    val text = title.trim()
    if (!text.startsWith("G")) return false
    val body = text.substring(1)
    val semicolon = body.indexOf(';')
    val control = if (semicolon >= 0) body.substring(0, semicolon) else body
    if (control.isEmpty()) return false
    for (pair in control.split(',')) {
        if (pair.indexOf('=') != 1 || !pair[0].isAsciiLetterOrDigit(lettersOnly = true)) return false
        val value = pair.substring(2)
        if (value.isEmpty() || !value.all { it.isAsciiLetterOrDigit() || it == '-' }) return false
    }
    if (semicolon < 0) return true
    return body.substring(semicolon + 1).all { it.isAsciiLetterOrDigit() || it == '+' || it == '/' || it == '=' }
}

private fun Char.isAsciiLetterOrDigit(lettersOnly: Boolean = false): Boolean =
    this in 'a'..'z' || this in 'A'..'Z' || (!lettersOnly && this in '0'..'9')
