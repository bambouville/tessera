package com.bambouville.tessera.feature.artifacts

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.currentStateAsState
import androidx.lifecycle.Lifecycle
import com.bambouville.tessera.core.bridge.SharedArtifactTab
import com.bambouville.tessera.core.bridge.SharedArtifacts
import com.bambouville.tessera.core.bridge.SharedArtifactsCacheState
import com.bambouville.tessera.core.bridge.SharedArtifactsKind
import com.bambouville.tessera.core.bridge.SharedArtifactsTarget
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraEmptyState
import com.bambouville.tessera.design.TesseraHairline
import com.bambouville.tessera.design.TesseraIconButton
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.TesseraType
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactDiffView
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactDocumentView
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactWebView
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactWebViewController
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactWebViewState
import com.bambouville.tessera.feature.artifacts.viewers.artifactShareChooser
import com.bambouville.tessera.feature.artifacts.viewers.artifactWebViewOrigin
import com.bambouville.tessera.feature.artifacts.viewers.stageArtifactExport
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * What the browser's keyboard shortcuts reach in the tab on screen. The tab
 * binds its own actions while it is composed.
 */
@Stable
internal class ArtifactTabCommands {
    private var owner: String? = null
    private var actions = ArtifactTabActions()

    val tabId: String? get() = owner
    fun reload() = actions.reload()
    fun back() = actions.back()
    fun forward() = actions.forward()
    fun editAddress() = actions.editAddress()

    internal fun bind(tabId: String, actions: ArtifactTabActions) { owner = tabId; this.actions = actions }
    internal fun unbind(tabId: String) { if (owner == tabId) { owner = null; actions = ArtifactTabActions() } }
}

internal data class ArtifactTabActions(
    val reload: () -> Unit = {},
    val back: () -> Unit = {},
    val forward: () -> Unit = {},
    val editAddress: () -> Unit = {},
)

/** Forwarded pages have a live local listener; external loopback pages do not. */
internal fun artifactTabHidesBrowser(content: ArtifactContent, currentUrl: String): Boolean =
    content is ArtifactContent.ExternalPage && SharedArtifacts.webPolicy(currentUrl).loopback

/**
 * One tab with its chrome: a Material top app bar whose title is the address
 * (host and freshness, so no separate cached-copy banner), with at most comment
 * mode, share and the overflow menu as actions. Wide windows also put back,
 * forward and reload beside the address; a phone keeps them in a bottom bar.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ArtifactTabScreen(
    store: ArtifactsUiStore,
    tab: SharedArtifactTab,
    revision: Long,
    nowMillis: Long,
    onBack: () -> Unit,
    onNewTab: () -> Unit,
    onClosed: () -> Unit,
    modifier: Modifier = Modifier,
    wide: Boolean = false,
    /** The address field sent the user to another tab: a switch-to row, a change, or another host. */
    onOpenTab: (String) -> Unit = {},
    /** Editing ended in the field; focus returns to the browser so its shortcuts keep working. */
    onReleaseFocus: () -> Unit = {},
    commands: ArtifactTabCommands? = null,
) {
    if (tab.isChangeset()) {
        ChangesetTabScreen(store, tab, onBack, modifier, commands, revision, onOpenTab, onReleaseFocus)
        return
    }
    val tokens = LocalTesseraTokens.current
    val lifecycleState by LocalLifecycleOwner.current.lifecycle.currentStateAsState()
    val pageOnScreen = !LocalArtifactsLocked.current && lifecycleState.isAtLeast(Lifecycle.State.STARTED)
    val chrome = artifactsChrome(wide = wide, tabShown = true)
    val content = remember(store, tab, revision) { store.content(tab.id) }
    val presentation = remember(store, tab, revision) { store.presentation(tab.id) }
    val filesReconnect = remember(store, tab, revision) { store.filesReconnect(tab.id) }
    val share = remember(store, tab, revision) { store.share(tab.id) }
    val reconnectCached = filesReconnect != null &&
        (presentation.state == SharedArtifactsCacheState.Cached || presentation.state == SharedArtifactsCacheState.Stale)
    val controller = remember(tab.id) { ArtifactWebViewController() }
    val pageUrl = when (content) {
        is ArtifactContent.ExternalPage -> content.url
        is ArtifactContent.ServedPage -> content.url
        is ArtifactContent.ForwardedPage -> content.url
        else -> null
    }
    // The viewer survives another path on the same origin, and so does its history.
    var webState by remember(tab.id, pageUrl?.let(::artifactWebViewOrigin)) { mutableStateOf(ArtifactWebViewState(if (tab.isExternal) tab.currentURL ?: pageUrl.orEmpty() else pageUrl.orEmpty())) }
    val documentReviewLimit by androidx.compose.runtime.produceState(false,content){
        value=kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO){
            (content as? ArtifactContent.Document)?.file?.length()?.let{it>com.bambouville.tessera.core.bridge.SharedDocumentReview.MAX_SOURCE_BYTES}==true
        }
    }
    val reviewLookup=Triple(tab.id,tab.target,webState.url.substringBefore('#').takeIf{pageUrl!=null})
    val reviewable = content !is ArtifactContent.ServedPage ||
        content.interceptor.reviewResourcePath(reviewLookup.third.orEmpty().ifBlank { content.url })?.let(::documentReviewServedHtml) == true
    val documentReviewResult by androidx.compose.runtime.produceState<Pair<Triple<String,SharedArtifactsTarget,String?>,DocumentReviewController?>?>(null, store, reviewLookup, content, reviewable) {
        // Asked on every navigation: the store unbinds a page that left HTML.
        value = reviewLookup to store.documentReviewController(tab.id, reviewLookup.third)
    }
    val documentReview=documentReviewResult?.takeIf{reviewable && it.first==reviewLookup}?.second
    val commentMode = store.reading.commentMode(tab.id)
    val reviewState = documentReview?.state?.collectAsStateWithLifecycle()?.value
    LaunchedEffect(documentReview, commentMode) { documentReview?.commentMode(commentMode) }
    var notice by remember(tab.id) { mutableStateOf<String?>(null) }
    var editing by remember(tab.id) { mutableStateOf<TextFieldValue?>(null) }
    var sharing by remember(tab.id) { mutableStateOf(false) }
    val context = LocalContext.current
    val clipboard = LocalClipboard.current
    val keyboard = LocalSoftwareKeyboardController.current
    val scope = rememberCoroutineScope()
    val page = tab.kind == SharedArtifactsKind.Pages
    // A page whose forward failed has no viewer to reload; the store loads it again.
    val canRetry = presentation.canRefresh && (content as? ArtifactContent.Unavailable)?.reason is ArtifactUnavailable.Failed
    val canReconnect = filesReconnect == ArtifactFilesReconnect.Available || filesReconnect is ArtifactFilesReconnect.Failed
    val canReload = if (page) presentation.canRefresh && pageUrl != null || canRetry || canReconnect
        else tab.target is SharedArtifactsTarget.File && (presentation.canRefresh || canReconnect)
    val address = artifactAddressText(tab, webState.url.takeIf { pageUrl != null })
    val opened by rememberUpdatedState(onOpenTab)
    val release by rememberUpdatedState(onReleaseFocus)

    val reload: () -> Unit = {
        if (!canReload) Unit
        else if (filesReconnect != null) store.connectFiles(tab.id)
        else if (page && pageUrl != null) controller.reload()
        else store.refresh(tab.id)
    }
    DisposableEffect(documentReview, reload) {
        documentReview?.onRetryPage = reload
        onDispose { documentReview?.onRetryPage = null }
    }
    val goBack: () -> Unit = { if (pageUrl != null) controller.goBack() }
    val goForward: () -> Unit = { if (pageUrl != null) controller.goForward() }
    val editAddress: () -> Unit = {
        val current = editing
        // Ctrl+L while editing selects the whole field again, as a browser does.
        editing = if (current == null) artifactAddressEditValue(address)
            else current.copy(selection = TextRange(0, current.text.length))
    }
    val endEditing: (Boolean) -> Unit = { tappedAway ->
        editing = null
        if (!tappedAway) { keyboard?.hide(); release() }
    }
    val submitter = rememberArtifactOpenSubmitter(store, ArtifactOpenPlacement.Navigate(tab.id)) { id ->
        endEditing(false)
        if (id != tab.id) opened(id)
    }
    // Resolved in composition, so a configuration change re-resolves them.
    val shareTitle = (share as? ArtifactShare.Ready)?.let { stringResource(R.string.artifacts_share_chooser, it.displayName) }
    val shareReason = (share as? ArtifactShare.Unavailable)?.let { stringResource(artifactShareReason(it.reason)) }
    val shareFailed = stringResource(R.string.artifacts_share_failed)
    val noBrowser = stringResource(R.string.artifacts_no_browser)
    val browserFailed = stringResource(R.string.artifacts_browser_failed)
    val linkFailed = stringResource(R.string.artifacts_link_failed)
    val deviceUriHandler = LocalUriHandler.current
    val openDocumentLink: (String) -> Unit = { link ->
        val home = store.quickOpenHosts.firstOrNull { it.id == tab.hostId }?.home
        when (val route = artifactDocumentLinkRoute(link, tab, home)) {
            is ArtifactDocumentLinkRoute.Open -> scope.launch {
                notice = if (store.openDocumentLink(route.request, tab)) null else linkFailed
            }
            // The core reads a scheme in any case; an intent filter matches only lowercase.
            ArtifactDocumentLinkRoute.External -> try { deviceUriHandler.openUri(link.toUri().normalizeScheme().toString()) }
                catch (_: ActivityNotFoundException) { notice = noBrowser }
                catch (_: IllegalArgumentException) { notice = noBrowser }
            ArtifactDocumentLinkRoute.Refused -> notice = linkFailed
            ArtifactDocumentLinkRoute.Ignored -> Unit
        }
    }
    val shareNow: () -> Unit = shareNow@{
        when (val offer = share) {
            is ArtifactShare.Ready -> {
                if (sharing) return@shareNow
                sharing = true
                notice = null
                val title = shareTitle.orEmpty()
                scope.launch {
                    try {
                        val staged = stageArtifactExport(context.applicationContext, offer.file, offer.displayName)
                        context.startActivity(artifactShareChooser(context, staged, offer.displayName, title))
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        notice = shareFailed
                    } finally {
                        sharing = false
                    }
                }
            }
            is ArtifactShare.Unavailable -> notice = shareReason
            null -> Unit
        }
    }

    if (commands != null) {
        SideEffect {
            commands.bind(tab.id, ArtifactTabActions(reload = reload, back = goBack, forward = goForward, editAddress = editAddress))
        }
        DisposableEffect(commands, tab.id) { onDispose { commands.unbind(tab.id) } }
    }
    BackHandler {
        if (pageUrl == null || !controller.goBack()) onBack()
    }
    // Declared later, so it wins while the address is being edited.
    BackHandler(enabled = editing != null) { endEditing(false) }

    val live = store.isLive(tab.hostId)
    val freshness = artifactFreshness(tab, presentation, live, nowMillis)
    val addressBar: @Composable (Modifier) -> Unit = { barModifier ->
        ArtifactAddressBar(
            tab = tab, address = address, live = live, editing = editing,
            onEdit = { editing = it; submitter.clearMessage() },
            onCancel = endEditing,
            onSubmit = { text -> submitter.submit(text, tab.hostId) },
            modifier = barModifier, freshness = freshness,
        )
    }
    val pageHistory: @Composable () -> Unit = {
        TesseraIconButton(TesseraIcons.ChevronLeft, stringResource(R.string.artifacts_back), goBack,
            enabled = pageUrl != null && webState.canGoBack, modifier = Modifier.testTag("artifacts-page-back"))
        TesseraIconButton(TesseraIcons.ChevronRight, stringResource(R.string.artifacts_forward), goForward,
            enabled = pageUrl != null && webState.canGoForward, modifier = Modifier.testTag("artifacts-page-forward"))
    }
    val refreshButton: @Composable () -> Unit = {
        TesseraIconButton(TesseraIcons.Refresh, stringResource(R.string.artifacts_reload), reload,
            enabled = canReload, modifier = Modifier.testTag("artifacts-refresh"))
    }
    val history: @Composable () -> Unit = { pageHistory(); refreshButton() }
    val shareButton: @Composable () -> Unit = {
        share?.let { offer ->
            val label = stringResource(R.string.artifacts_share)
            val reason = shareReason.takeIf { offer is ArtifactShare.Unavailable }
            val preparing = stringResource(R.string.artifacts_sharing)
            if (sharing) {
                Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(
                        Modifier.size(16.dp).semantics { contentDescription = preparing },
                        color = tokens.fgMuted, strokeWidth = 2.dp,
                    )
                }
            } else {
                // An unavailable share stays tappable so it can say why; it draws as disabled.
                Box(Modifier.alpha(if (reason == null) 1f else 0.45f)) {
                    TesseraIconButton(TesseraIcons.Share, if (reason == null) label else "$label, $reason", shareNow,
                        modifier = Modifier.testTag("artifacts-share").semantics { if (reason != null) stateDescription = reason })
                }
            }
        }
    }

    val snackbar = remember(tab.id) { SnackbarHostState() }
    val reconnectFailure = (filesReconnect as? ArtifactFilesReconnect.Failed)?.takeIf { reconnectCached }?.let { artifactMessageText(it.message) }
    LaunchedEffect(reconnectFailure) { if (reconnectFailure != null) notice = reconnectFailure }
    LaunchedEffect(notice) {
        val text = notice ?: return@LaunchedEffect
        snackbar.showSnackbar(text)
        if (notice == text) notice = null
    }
    var composerFocused by remember(tab.id) { mutableStateOf(false) }
    val collapseChrome = reviewCollapsesChrome(isReviewCompactPhone(), composerFocused) && editing == null
    BoxWithConstraints(modifier.fillMaxSize()) {
    // A 700 dp window also contains a 300 dp overview. Size chrome for this tab.
    val toolbarWide = wide && maxWidth >= 600.dp
    val reviewWide = documentReviewUsesRail(maxWidth.value)
    Column(Modifier.fillMaxSize().testTag("artifacts-tab-${tab.id}")) {
        if (!collapseChrome) {
        TopAppBar(
            title = {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    if (toolbarWide) pageHistory()
                    addressBar(Modifier.weight(1f))
                    if (toolbarWide) refreshButton()
                }
            },
            navigationIcon = {
                TesseraIconButton(TesseraIcons.ChevronLeft, stringResource(R.string.artifacts_back_to_overview),
                    { if (editing != null) endEditing(false) else onBack() }, Modifier.testTag("artifacts-overview-back"))
            },
            actions = {
            if (editing == null && documentReview != null && reviewState?.reviewAvailable == true) {
                DocumentCommentModeButton(reviewState, commentMode) {
                    store.reading.setCommentMode(tab.id, !commentMode)
                    documentReview.commentMode(!commentMode)
                }
            }
            if (toolbarWide) shareButton()
            ArtifactTabMenu(
                tab = tab, canKeepAsRule = store.canKeepAsRule(tab.id),
                forwardNotice = (content as? ArtifactContent.ForwardedPage)?.let {
                    if (it.isEphemeral) stringResource(R.string.artifacts_forwarded_for_tab)
                    else stringResource(R.string.artifacts_forwarded_by_rule, it.ruleLabel)
                }, review = documentReview,
                reviewNotice = if (store.documentReviewEnabled && documentReviewLimit) stringResource(R.string.document_review_limit) else null,
                cachePresentation = presentation, nowMillis = nowMillis,
                onNewTab = if (chrome.menuNewTab) onNewTab else null,
                onPin = { store.setPinned(tab.id, !tab.pinned) },
                onClose = { store.close(tab.id); onClosed() },
                onCloseAll = { store.closeAll(tab.hostId); onClosed() },
                onKeepAsRule = { store.keepAsRule(tab.id) },
                onCopyPath = {
                    val path = ClipData.newPlainText("artifact path", if (tab.target is SharedArtifactsTarget.Web) artifactAddressText(tab, webState.url) else artifactTabAddress(tab))
                    scope.launch { clipboard.setClipEntry(ClipEntry(path)) }
                },
                hideBrowser = artifactTabHidesBrowser(content, webState.url),
                onOpenBrowser = if (content is ArtifactContent.ForwardedPage || content is ArtifactContent.ExternalPage) {
                    {
                        try {
                            context.startActivity(Intent(Intent.ACTION_VIEW, webState.url.toUri()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        } catch (_: ActivityNotFoundException) {
                            notice = noBrowser
                        } catch (_: SecurityException) {
                            notice = browserFailed
                        }
                    }
                } else null,
            )
            },
            // Large text keeps the two-line address readable instead of clipping it.
            expandedHeight = if (androidx.compose.ui.platform.LocalDensity.current.fontScale > 1.3f) 80.dp else TopAppBarDefaults.TopAppBarExpandedHeight,
            windowInsets = WindowInsets(0, 0, 0, 0),
            colors = TopAppBarDefaults.topAppBarColors(containerColor = tokens.panelBg, titleContentColor = tokens.fg,
                navigationIconContentColor = tokens.fgMuted, actionIconContentColor = tokens.fgMuted),
            modifier = Modifier.testTag("artifacts-toolbar"),
        )
        // Opening this host's Files connection from the refresh action.
        if (filesReconnect == ArtifactFilesReconnect.Connecting) {
            val connecting = stringResource(R.string.artifacts_connecting)
            LinearProgressIndicator(Modifier.fillMaxWidth().semantics { contentDescription = connecting }.testTag("artifacts-files-connecting"))
        } else HorizontalDivider(color = tokens.border)
        }
        DocumentReviewLayout(documentReview, reviewWide, Modifier.fillMaxWidth().weight(1f),
            composerFocusChanged = { composerFocused = it }) {
        Box(Modifier.fillMaxSize().testTag("artifacts-content")) {
            key(tab.id, tab.target) {
            CompositionLocalProvider(LocalArtifactReadingPlace provides store.reading.place(tab.id, tab.target)) {
            when (content) {
                ArtifactContent.Loading -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    val loading = stringResource(R.string.artifacts_loading_artifact)
                    CircularProgressIndicator(
                        Modifier.size(24.dp).semantics { contentDescription = loading },
                        color = tokens.fgMuted, strokeWidth = 2.dp,
                    )
                }
                is ArtifactContent.Document -> ArtifactDocumentView(
                    file = content.file, displayName = content.displayName,
                    reloadToken = content.reloadToken, stagedImages = content.stagedImages,
                    onLink = openDocumentLink,
                )
                is ArtifactContent.ExternalPage -> if (pageOnScreen) ArtifactWebView(
                    content.url, hostId = tab.hostId, showControls = false, controller = controller, isExternal = true, navigation = content.navigation,
                    throughHostLabel = tab.hostLabel,
                    onLoadThroughHost = if (store.canLoadThroughHost(tab.id, webState.url, webState.networkFailure)) { { store.loadThroughHost(tab.id, it, true) } } else null,
                    onTitleChanged = { if (it.isNotBlank() && it != tab.title) store.titleLearned(tab.id, it) },
                    onStateChanged = { webState = it }, onBack = onBack,
                    onOpenExternalTab = { address -> store.state.value.tabs.firstOrNull { it.id == tab.id }?.let { store.openExternal(address, it) } },
                    retainedPage = store.reading.page(tab.id, tab.hostId, content.url, null, content.navigation, external = true,
                        committedUrl = tab.currentURL, onCommittedUrl = { store.webNavigationCommitted(tab.id, it, tab.target) }),
                )
                is ArtifactContent.ServedPage -> if (pageOnScreen) ArtifactWebView(
                    content.url, hostId = tab.hostId, interceptor = content.interceptor, showControls = false, controller = controller,
                    onTitleChanged = { if (it.isNotBlank() && it != tab.title) store.titleLearned(tab.id, it) },
                    onStateChanged = { webState = it }, onBack = onBack,
                    onOpenExternalTab = { address -> store.state.value.tabs.firstOrNull { it.id == tab.id }?.let { store.openExternal(address, it) } },
                    retainedPage = store.reading.page(tab.id, tab.hostId, content.url,
                        (content as? ArtifactContent.ServedPage)?.interceptor,
                        (content as? ArtifactContent.ForwardedPage)?.navigation ?: 0),
                )
                is ArtifactContent.ForwardedPage -> if (pageOnScreen) ArtifactWebView(
                    content.url, hostId = tab.hostId, showControls = false, controller = controller,
                    reviewForwardAvailable = { address -> store.documentReviewForwardAvailable(tab.id, address) },
                    navigation = content.navigation,
                    onTitleChanged = { if (it.isNotBlank() && it != tab.title) store.titleLearned(tab.id, it) },
                    onStateChanged = { webState = it }, onBack = onBack,
                    onOpenExternalTab = { address -> store.state.value.tabs.firstOrNull { it.id == tab.id }?.let { store.openExternal(address, it) } },
                    retainedPage = store.reading.page(tab.id, tab.hostId, content.url,
                        (content as? ArtifactContent.ServedPage)?.interceptor,
                        content.navigation, committedUrl = artifactPageReadingUrl(tab, content.url),
                        onCommittedUrl = { store.webNavigationCommitted(tab.id, it, tab.target) }),
                    // Private sites through one host each keep their own cookie jar.
                    throughHostURL = (tab.target as? SharedArtifactsTarget.Web)?.takeIf { it.throughHost }?.url,
                )
                is ArtifactContent.Change -> Column(Modifier.fillMaxSize()) {
                    val access = com.bambouville.tessera.design.LocalChangesetAccess.current
                    // Retries like the Files row: a restored tab composes before
                    // the route or foreground state is ready.
                    val location = com.bambouville.tessera.files.rememberChangesetLocation(tab.hostId,
                        content.path.takeIf { it.startsWith('/') }?.substringBeforeLast('/'))
                    location?.let { found -> TextButton({ access?.open(tab.hostId, found.directoryToken, content.path) }, Modifier.heightIn(min = 48.dp).testTag("changeset-all-changes")) {
                        Text(stringResource(R.string.changeset_all_changes))
                    } }
                    ArtifactDiffView(content.diff, Modifier.weight(1f))
                }
                is ArtifactContent.Unavailable -> ArtifactUnavailableView(
                    content.reason, tab.hostLabel, filesReconnect = filesReconnect, onConnectFiles = { store.connectFiles(tab.id) },
                    onRetry = if (canRetry) { { store.refresh(tab.id) } } else null,
                )
            }
            }
            }
            if (editing != null) {
                ArtifactAddressSuggestions(store, tab, revision, editing?.text.orEmpty(), submitter) { endEditing(false) }
            }
        }
        }
        if (!collapseChrome && documentPhoneToolbar(toolbarWide, reviewState?.reviewAvailable == true, commentMode)) {
            HorizontalDivider(color = tokens.border)
            Row(Modifier.fillMaxWidth().background(tokens.panelBg).testTag("artifacts-bottom-toolbar").padding(horizontal = 8.dp, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                history()
                Box(Modifier.weight(1f))
                shareButton()
            }
        }

    }
    SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).padding(bottom = 64.dp).testTag("artifacts-tab-notice"))
    }
}

/**
 * Suggestions under the address field, covering the page like a browser's
 * omnibox. Picking one navigates this tab; an open tab is a switch-to row.
 * Tapping the empty space below them ends editing.
 */
@Composable
internal fun ArtifactAddressSuggestions(
    store: ArtifactsUiStore,
    tab: SharedArtifactTab,
    revision: Long,
    input: String,
    submitter: ArtifactOpenSubmitter,
    onDismiss: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    val state by store.state.collectAsStateWithLifecycle()
    val suggestions = artifactEditingSuggestions(artifactSuggestions(store, state, revision, input, tab.hostId), tab.id)
    Column(
        Modifier.fillMaxSize().background(tokens.panelBg)
            .clickable(interactionSource = remember { MutableInteractionSource() }, indication = null, onClick = onDismiss)
            .testTag("artifacts-address-suggestions"),
    ) {
        LazyColumn(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
            submitter.message?.let { text ->
                item(key = "message") {
                    Text(artifactMessageText(text), Modifier.fillMaxWidth().padding(vertical = 12.dp).testTag("artifacts-address-message"),
                        style = TesseraType.bodySmall, color = if (submitter.failed) tokens.red else tokens.fgMuted)
                }
            }
            artifactSuggestionItems(suggestions, enabled = !submitter.submitting) { suggestion ->
                submitter.choose(suggestion, tab.hostId)
            }
        }
    }
}

internal fun artifactShareReason(reason: String): Int = when (reason) {
    ARTIFACT_SHARE_TOO_LARGE -> R.string.artifacts_share_too_large
    ARTIFACT_SHARE_NOT_DOWNLOADED -> R.string.artifacts_share_not_downloaded
    else -> R.string.artifacts_share_downloading
}

@Composable
private fun ArtifactFilesReconnectAction(reconnect: ArtifactFilesReconnect, label: String, onClick: () -> Unit) {
    val tokens = LocalTesseraTokens.current
    if (reconnect == ArtifactFilesReconnect.Connecting) {
        val connecting = stringResource(R.string.artifacts_connecting)
        Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
            CircularProgressIndicator(
                Modifier.size(16.dp).semantics { contentDescription = connecting },
                color = tokens.fgMuted, strokeWidth = 2.dp,
            )
        }
    } else {
        TextButton(onClick, Modifier.heightIn(min = 48.dp).testTag("artifacts-files-reconnect"),
            colors = ButtonDefaults.textButtonColors(contentColor = tokens.accent)) {
            Text(label, style = TesseraType.button)
        }
    }
}

@Composable
internal fun ArtifactUnavailableView(
    reason: ArtifactUnavailable,
    hostLabel: String,
    modifier: Modifier = Modifier,
    filesReconnect: ArtifactFilesReconnect? = null,
    onConnectFiles: () -> Unit = {},
    /** A failed load worth another try while its host is reachable. */
    onRetry: (() -> Unit)? = null,
) {
    if ((reason == ArtifactUnavailable.Offline || reason == ArtifactUnavailable.NoForwarding) && filesReconnect != null) {
        val notLoaded = if (reason == ArtifactUnavailable.NoForwarding) R.string.artifacts_no_page_connection else R.string.artifacts_not_loaded
        TesseraEmptyState(
            title = stringResource(if (filesReconnect is ArtifactFilesReconnect.Failed) R.string.artifacts_load_failed else notLoaded),
            body = (filesReconnect as? ArtifactFilesReconnect.Failed)?.let { artifactMessageText(it.message) }
                ?: stringResource(R.string.artifacts_load_opens_files, hostLabel),
            icon = TesseraIcons.File,
            action = { ArtifactFilesReconnectAction(filesReconnect, stringResource(R.string.artifacts_load), onConnectFiles) },
            modifier = modifier.fillMaxSize().testTag("artifacts-unavailable"),
        )
        return
    }
    val message = when (reason) {
        ArtifactUnavailable.Offline -> stringResource(R.string.artifacts_connect_to_load, hostLabel)
        ArtifactUnavailable.NoForwarding -> stringResource(R.string.artifacts_mosh_pages)
        is ArtifactUnavailable.TooLarge -> stringResource(
            R.string.artifacts_too_large_to_preview,
            artifactByteCount(reason.bytes) ?: stringResource(R.string.artifacts_unknown_size),
        )
        ArtifactUnavailable.Missing -> stringResource(R.string.artifacts_file_gone, hostLabel)
        is ArtifactUnavailable.Failed -> artifactMessageText(reason.message)
    }
    TesseraEmptyState(
        title = stringResource(when (reason) {
            ArtifactUnavailable.Offline -> R.string.artifacts_offline
            ArtifactUnavailable.NoForwarding -> R.string.artifacts_page_unavailable
            ArtifactUnavailable.Missing -> R.string.artifacts_file_missing
            else -> R.string.artifacts_preview_unavailable
        }),
        body = message, icon = TesseraIcons.File,
        action = onRetry?.takeIf { reason is ArtifactUnavailable.Failed }?.let { retry ->
            {
                TextButton(retry, Modifier.heightIn(min = 48.dp).testTag("artifacts-retry"),
                    colors = ButtonDefaults.textButtonColors(contentColor = LocalTesseraTokens.current.accent)) {
                    Text(stringResource(R.string.artifacts_retry), style = TesseraType.button)
                }
            }
        },
        modifier = modifier.fillMaxSize().testTag("artifacts-unavailable"),
    )
}
