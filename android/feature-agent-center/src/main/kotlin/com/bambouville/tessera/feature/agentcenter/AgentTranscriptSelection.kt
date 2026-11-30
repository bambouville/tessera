package com.bambouville.tessera.feature.agentcenter

import androidx.core.net.toUri
import androidx.compose.foundation.text.contextmenu.builder.TextContextMenuBuilderScope
import androidx.compose.foundation.text.contextmenu.builder.item
import androidx.compose.foundation.text.contextmenu.modifier.appendTextContextMenuComponents
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.text.selection.SelectionState
import androidx.compose.foundation.text.selection.rememberSelectionState
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import android.content.Context
import android.content.Intent
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.bambouville.tessera.core.bridge.SharedArtifacts
import com.bambouville.tessera.core.bridge.SharedArtifactsLinkClass
import com.bambouville.tessera.design.ArtifactOpenOrigin
import com.bambouville.tessera.design.ArtifactOpenRequest
import com.bambouville.tessera.design.ArtifactOpener
import com.bambouville.tessera.markdown.LocalMarkdownLinkContextMenu
import com.bambouville.tessera.files.RemoteSelectionPathResolver
import com.bambouville.tessera.files.SelectedArtifactLinkRoute
import com.bambouville.tessera.files.SelectedArtifactLinks

/** A Markdown destination is a path unless it names another URL scheme.
 * Strip raw URL components/editor locations, then decode once, preserving +.
 */
internal fun agentTranscriptLinkPath(destination: String): String? {
    var path = destination.trim()
    if (path.isEmpty() || path.length > 4_096 || path.startsWith('#') || path.startsWith('?')) return null
    if (path.substringBefore(':').lowercase() in setOf("mailto", "tel")) return null
    if (path.startsWith("file:", ignoreCase = true)) {
        val uri = runCatching { java.net.URI(path) }.getOrNull() ?: return null
        if (!uri.host.isNullOrEmpty() && !uri.host.equals("localhost", ignoreCase = true)) return null
        if (uri.rawUserInfo != null || uri.port != -1) return null
        path = uri.rawPath ?: return null
        if (!path.startsWith('/')) return null
    } else {
        path = path.substringBefore('?').substringBefore('#')
    }
    // Encoded delimiters are filename characters, never editor locations.
    path = AGENT_EDITOR_LOCATION.replace(path, "")
    if (AGENT_LINK_SCHEME.containsMatchIn(path)) return null
    path = runCatching { java.net.URLDecoder.decode(path.replace("+", "%2B"), "UTF-8") }.getOrNull() ?: return null
    return path.takeIf { it.isNotEmpty() && it.none(Char::isISOControl) }
}

private val AGENT_EDITOR_LOCATION = Regex(":\\d+(?::\\d+)?$")
private val AGENT_LINK_SCHEME = Regex("^[A-Za-z][A-Za-z0-9+.-]*:")

/** A transcript path action, carried out by the thread's bound session. */
enum class AgentSelectionPathAction { OpenInArtifacts, RevealInFiles }

/** What the transcript menu knows about the thread a selection came from. */
internal data class AgentSelectionContext(
    val hostId: String,
    /** The thread's bound live session; null when the thread is not bound. */
    val liveSessionId: String?,
    /** That session's transport is connected right now. */
    val sessionConnected: Boolean,
    val openerAvailable: Boolean,
)

/** The items one selection adds after Copy and Select all, which it never touches. */
internal sealed interface AgentSelectionMenu {
    data object None : AgentSelectionMenu
    /** A port on the thread host's own loopback: Open in Artifacts, never Reveal. */
    data class Link(val request: ArtifactOpenRequest, val browser: Boolean = true) : AgentSelectionMenu
    /** A plausible remote path, read with the terminal's own candidate logic. */
    data class Path(val open: Boolean, val reveal: Boolean) : AgentSelectionMenu
}

/**
 * The terminal's selection menu, read for a transcript: the shared link
 * classifier first, then the terminal's path gate. Unlike the terminal, a URL
 * the classifier recognises but cannot open (external, refused) offers
 * nothing — transcript prose is full of links, and both path actions would
 * only miss on one. Reveal needs the bound session connected; nothing here
 * ever connects one.
 */
internal fun agentSelectionMenu(
    selection: String,
    context: AgentSelectionContext,
    classifyLink: (String) -> SharedArtifactsLinkClass = SharedArtifacts::classifyLink,
    isPlausiblePath: (String) -> Boolean = RemoteSelectionPathResolver::isPlausiblePath,
    webPolicy: (String) -> com.bambouville.tessera.core.bridge.SharedArtifactsWebPolicy = SharedArtifacts::webPolicy,
): AgentSelectionMenu {
    val trimmed = selection.trim()
    // A paragraph never reaches the native classifier: no link or path is this long.
    if (trimmed.isEmpty() || trimmed.length > MAX_ACTIONABLE_SELECTION || context.hostId.isBlank()) {
        return AgentSelectionMenu.None
    }
    // A menu must open even if the classifier cannot answer; it then adds nothing.
    val link = runCatching { classifyLink(trimmed) }.getOrNull() ?: return AgentSelectionMenu.None
    when (link) {
        is SharedArtifactsLinkClass.RemoteLoopback -> {
            val route = SelectedArtifactLinks.route(trimmed, context.hostId, context.liveSessionId, context.openerAvailable, webPolicy = webPolicy) { link }
            return if (route is SelectedArtifactLinkRoute.Page) AgentSelectionMenu.Link(route.request, browser = false) else AgentSelectionMenu.None
        }
        SharedArtifactsLinkClass.External -> {
            val route = SelectedArtifactLinks.route(trimmed, context.hostId, context.liveSessionId, context.openerAvailable, webPolicy = webPolicy) { link }
            return if (route is SelectedArtifactLinkRoute.Web) AgentSelectionMenu.Link(route.request) else AgentSelectionMenu.None
        }
        SharedArtifactsLinkClass.Refused -> return AgentSelectionMenu.None
        SharedArtifactsLinkClass.Unsupported -> Unit
    }
    if (!isPlausiblePath(selection)) return AgentSelectionMenu.None
    val reveal = context.sessionConnected && context.liveSessionId != null
    return if (context.openerAvailable || reveal) AgentSelectionMenu.Path(context.openerAvailable, reveal) else AgentSelectionMenu.None
}

/** Open in Artifacts on a path with no connected bound session. */
internal sealed interface AgentHostLevelPathOpen {
    /** A host tab; it loads only over a Files channel that is already live. */
    data class Open(val request: ArtifactOpenRequest.File) : AgentHostLevelPathOpen
    /** The terminal's miss: nothing anchors a home-relative or relative path. */
    data class Miss(val message: String) : AgentHostLevelPathOpen
}

internal fun agentHostLevelPathOpen(selection: String, hostId: String, sessionHint: String?): AgentHostLevelPathOpen {
    RemoteSelectionPathResolver.absoluteCandidate(selection)?.let { path ->
        return AgentHostLevelPathOpen.Open(ArtifactOpenRequest.File(hostId, path, ArtifactOpenOrigin.TerminalSelection, sessionHint))
    }
    val candidate = RemoteSelectionPathResolver.pathCandidates(selection).firstOrNull() ?: selection.trim()
    return AgentHostLevelPathOpen.Miss(RemoteSelectionPathResolver.noDirectoryMessage(candidate))
}

/**
 * App wiring for transcript selections. Menu construction and item actions
 * read current thread and connection state.
 */
internal class AgentTranscriptSelectionActions(
    /** The thread's bound live session is connected right now. */
    val isSessionConnected: (AgentThreadDetail) -> Boolean,
    /** Hands a path to that session; the session reports any miss itself. */
    val onPathAction: (AgentThreadDetail, AgentSelectionPathAction, String) -> Unit,
    val onMiss: (String) -> Unit,
    /** The bound session went away between the menu and the tap. */
    val onSessionUnavailable: () -> Unit,
)

/** One transcript's view of [AgentTranscriptSelectionActions], for the thread on screen. */
internal class AgentTranscriptSelectionScope(
    private val actions: AgentTranscriptSelectionActions,
    private val detail: () -> AgentThreadDetail,
    private val opener: ArtifactOpener?,
    /** Authoritative thread directory, read at the time a link is opened. */
    private val directory: () -> String? = { detail().provenDirectories.singleOrNull() },
    /** Leaves the composer before another screen comes up, as an edit card's "open as a tab" does. */
    private val beforeLeaving: () -> Unit,
) {
    fun menu(selection: String): AgentSelectionMenu {
        val thread = detail()
        return agentSelectionMenu(selection, AgentSelectionContext(
            hostId = thread.row.hostID,
            liveSessionId = thread.liveSessionID(),
            sessionConnected = actions.isSessionConnected(thread),
            openerAvailable = opener != null,
        ))
    }

    /** Link menus classify the destination, rather than the displayed label. */
    fun linkMenu(destination: String): AgentSelectionMenu {
        if (agentTranscriptLinkPath(destination) == null) return menu(destination)
        val thread = detail()
        val reveal = thread.liveSessionID() != null && actions.isSessionConnected(thread)
        return if (opener != null || reveal) AgentSelectionMenu.Path(opener != null, reveal) else AgentSelectionMenu.None
    }

    /** True when this destination was a path, including an ordinary miss. */
    fun openLinkPath(destination: String): Boolean {
        val path = agentTranscriptLinkPath(destination) ?: return false
        val selection = if (path.startsWith('/') || path.startsWith('~')) path else {
            RemoteSelectionPathResolver.expandExactPath(path, homePath = null, currentDirectory = directory()) ?: run {
                actions.onMiss(RemoteSelectionPathResolver.noDirectoryMessage(path))
                return true
            }
        }
        openExactPath(selection)
        return true
    }

    /** Preserve structured destinations through the existing session callback. */
    private fun openExactPath(path: String) {
        val thread = detail()
        if (thread.liveSessionID() != null && actions.isSessionConnected(thread)) {
            beforeLeaving()
            actions.onPathAction(thread, AgentSelectionPathAction.OpenInArtifacts,
                RemoteSelectionPathResolver.exactPathAction(path))
            return
        }
        val opener = opener ?: return
        val absolute = RemoteSelectionPathResolver.expandExactPath(path, homePath = null, currentDirectory = null)
        if (absolute == null) {
            actions.onMiss(RemoteSelectionPathResolver.noDirectoryMessage(path))
            return
        }
        beforeLeaving()
        opener.open(ArtifactOpenRequest.File(thread.row.hostID, absolute, ArtifactOpenOrigin.TerminalSelection, thread.liveSessionID()))
    }

    fun openLink(request: ArtifactOpenRequest) {
        val opener = opener ?: return
        beforeLeaving()
        opener.open(request)
    }

    fun openPath(selection: String) {
        val thread = detail()
        if (thread.liveSessionID() != null && actions.isSessionConnected(thread)) {
            beforeLeaving()
            actions.onPathAction(thread, AgentSelectionPathAction.OpenInArtifacts, selection)
            return
        }
        val opener = opener ?: return
        when (val open = agentHostLevelPathOpen(selection, thread.row.hostID, thread.liveSessionID())) {
            is AgentHostLevelPathOpen.Open -> {
                beforeLeaving()
                opener.open(open.request)
            }
            is AgentHostLevelPathOpen.Miss -> actions.onMiss(open.message)
        }
    }

    fun revealPath(selection: String) {
        val thread = detail()
        if (thread.liveSessionID() == null || !actions.isSessionConnected(thread)) {
            actions.onSessionUnavailable()
            return
        }
        actions.onPathAction(thread, AgentSelectionPathAction.RevealInFiles, selection)
    }
}

/** Provided around the transcript list only: no other text menu gains items. */
internal val LocalAgentTranscriptSelection = compositionLocalOf<AgentTranscriptSelectionScope?> { null }

/** Copy's own text: every selected text in layout order, joined as Copy joins them. */
internal fun SelectionState.joinedSelectedText(): String = selectedTexts.joinToString("\n") { it.text }

private object AgentSelectionOpenKey
private object AgentSelectionBrowserKey
private object AgentSelectionRevealKey

private fun TextContextMenuBuilderScope.agentSelectionItems(
    scope: AgentTranscriptSelectionScope,
    selection: String,
    openLabel: String,
    revealLabel: String,
    browserLabel: String,
    openBrowser: (String) -> Unit,
) {
    when (val menu = scope.menu(selection)) {
        AgentSelectionMenu.None -> Unit
        is AgentSelectionMenu.Link -> {
            separator()
            item(AgentSelectionOpenKey, openLabel) { close(); scope.openLink(menu.request) }
            if (menu.browser) item(AgentSelectionBrowserKey, browserLabel) { close(); openBrowser(selection.trim()) }
        }
        is AgentSelectionMenu.Path -> {
            separator()
            if (menu.open) item(AgentSelectionOpenKey, openLabel) { close(); scope.openPath(selection) }
            if (menu.reveal) item(AgentSelectionRevealKey, revealLabel) { close(); scope.revealPath(selection) }
        }
    }
}

/**
 * A transcript `SelectionContainer` whose long-press toolbar and right-click
 * menu gain the terminal's selection items. Outside a transcript it is a
 * plain `SelectionContainer`. The selected text is read from the container's
 * own state when the menu is built; the clipboard is never involved.
 */
@Composable
internal fun AgentTranscriptSelectionContainer(content: @Composable () -> Unit) {
    val scope = LocalAgentTranscriptSelection.current
    val state = rememberSelectionState()
    val openLabel = stringResource(R.string.agent_selection_open_in_artifacts)
    val revealLabel = stringResource(R.string.agent_selection_reveal_in_files)
    val browserLabel = stringResource(R.string.agent_open_in_browser)
    val context = LocalContext.current
    val modifier = remember(scope, state, openLabel, revealLabel, browserLabel, context) {
        if (scope == null) Modifier
        else Modifier.appendTextContextMenuComponents {
            agentSelectionItems(scope, state.joinedSelectedText(), openLabel, revealLabel, browserLabel) { agentOpenSystemLink(context, it) }
        }
    }
    var contextLink by remember { mutableStateOf<String?>(null) }
    // Foundation's LinkAnnotation overlay handles taps but prevents the parent
    // selection long press. Markdown keeps that accessible link and asks this
    // same transcript scope for actions on touch-hold or mouse right-click.
    Box {
        CompositionLocalProvider(LocalMarkdownLinkContextMenu provides
            if (scope == null) null else { link: String -> contextLink = link }) {
            SelectionContainer(state, modifier, content)
        }
        val link = contextLink
        DropdownMenu(expanded = link != null, onDismissRequest = { contextLink = null }) {
            if (link != null && scope != null) {
                val menu = scope.linkMenu(link)
                if (menu is AgentSelectionMenu.Link) {
                    DropdownMenuItem(text = { Text(openLabel) }, onClick = {
                        contextLink = null
                        scope.openLink(menu.request)
                    })
                    if (menu.browser) DropdownMenuItem(text = { Text(browserLabel) }, onClick = {
                        contextLink = null
                        agentOpenSystemLink(context, link)
                    })
                }
                if (menu is AgentSelectionMenu.Path && menu.open) {
                    DropdownMenuItem(text = { Text(openLabel) }, onClick = {
                        contextLink = null
                        scope.openLinkPath(link)
                    })
                }
                DropdownMenuItem(text = { Text(stringResource(android.R.string.copy)) }, onClick = {
                    contextLink = null
                    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
                    clipboard.setPrimaryClip(android.content.ClipData.newPlainText("", link))
                })
            }
        }
    }
}

/** Longer than any path the terminal's gate accepts or any link worth opening. */
private const val MAX_ACTIONABLE_SELECTION = 8_192


internal fun agentOpenSystemLink(context: Context, address: String) {
    val scheme = address.toUri().scheme?.lowercase()
    if (scheme in setOf("http", "https")) { if (SharedArtifacts.webPolicy(address).let { !it.valid || it.loopback }) return }
    else if (scheme !in setOf("mailto", "tel")) return
    try { context.startActivity(Intent(Intent.ACTION_VIEW, address.toUri()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    catch (_: android.content.ActivityNotFoundException) {} catch (_: SecurityException) {}
}
