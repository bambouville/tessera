package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.SharedArtifactTab
import com.bambouville.tessera.core.bridge.SharedArtifactsCachePresentation
import com.bambouville.tessera.core.bridge.SharedArtifactsFilter
import com.bambouville.tessera.core.bridge.SharedArtifactsOverview
import com.bambouville.tessera.core.bridge.SharedArtifactsQuickOpenHost
import com.bambouville.tessera.core.bridge.SharedArtifactsState
import com.bambouville.tessera.core.bridge.SharedArtifactsSuggestion
import com.bambouville.tessera.core.bridge.SharedArtifactsTarget
import com.bambouville.tessera.design.ArtifactOpenRequest
import kotlinx.coroutines.flow.StateFlow

internal interface ArtifactsUiStore {
    val state: StateFlow<SharedArtifactsState>
    val revision: StateFlow<Long>
    /** Outlives the screen, so leaving the Artifacts tab keeps the overview or tab the user was on. */
    val documentReviewEnabled:Boolean get()=false
    val route: ArtifactsBrowserRoute
    suspend fun documentReviewController(tabId: String, pageURL: String? = null): DocumentReviewController? = null
    /** True only while this forwarded tab still holds the forward serving [url]; never acquires one. */
    suspend fun documentReviewForwardAvailable(tabId: String, url: String): Boolean = false
    suspend fun reviewController(tabId: String): ChangesetReviewController? = null
    val reading: ArtifactBrowserReadingStore
    fun overview(query: String): SharedArtifactsOverview
    fun content(tabId: String): ArtifactContent
    fun presentation(tabId: String): SharedArtifactsCachePresentation
    fun filesReconnect(tabId: String): ArtifactFilesReconnect?
    fun isLive(hostId: String): Boolean
    /** A connected SSH session for the host (its exec route), a Files channel or a forward: what iOS calls live.
     *  Change sets and document reviews run over the session's exec route with no Files channel. */
    fun hasLiveSession(hostId: String): Boolean = isLive(hostId)
    fun select(tabId: String)
    fun close(tabId: String)
    fun closeAll(hostId: String)
    fun setPinned(tabId: String, pinned: Boolean)
    fun setFilter(filter: SharedArtifactsFilter)
    fun refresh(tabId: String)
    fun connectFiles(tabId: String)
    fun noteVisible(tabId: String?)
    fun noteOverviewVisible(owner: Any, visible: Boolean) {}
    fun webNavigationCommitted(tabId: String, url: String, target: SharedArtifactsTarget) {}
    fun titleLearned(tabId: String, title: String)
    fun canKeepAsRule(tabId: String): Boolean
    fun keepAsRule(tabId: String)
    val quickOpenHosts: List<SharedArtifactsQuickOpenHost>
    fun quickOpenSuggestions(input: String, currentHostId: String?): List<SharedArtifactsSuggestion>
    suspend fun quickOpen(
        input: String, currentHostId: String?, placement: ArtifactOpenPlacement = ArtifactOpenPlacement.NewTab,
    ): ArtifactQuickOpenOutcome
    /** Reopens the most recently closed tab, if any, as a new selected tab. */
    fun reopenClosed()
    fun openExternal(url: String, tab: SharedArtifactTab) {}
    suspend fun openDocumentLink(request: ArtifactOpenRequest, from: SharedArtifactTab): Boolean = false
    fun canLoadThroughHost(tabId: String, url: String, networkFailure: Boolean): Boolean = false
    fun loadThroughHost(tabId: String, url: String, networkFailure: Boolean) {}
    fun share(tabId: String): ArtifactShare?
}

internal class LiveArtifactsUiStore(private val store: ArtifactsStore) : ArtifactsUiStore, ArtifactQuickOpenSuggestionSource {
    override suspend fun documentReviewController(tabId: String, pageURL: String?) = store.documentReviewController(tabId, pageURL)
    override suspend fun documentReviewForwardAvailable(tabId: String, url: String) = store.documentReviewForwardAvailable(tabId, url)
    override suspend fun reviewController(tabId: String) = store.reviewController(tabId)
    override val state get() = store.state
    override val revision get() = store.revision
    override val documentReviewEnabled get()=store.documentReviewEnabled
    override val route get() = store.browserRoute
    override val reading get() = store.browserReading
    override fun overview(query: String) = store.overview(query)
    override fun content(tabId: String) = store.content(tabId)
    override fun presentation(tabId: String) = store.presentation(tabId)
    override fun filesReconnect(tabId: String) = store.filesReconnect(tabId)
    override fun isLive(hostId: String) = store.isLive(hostId)
    override fun hasLiveSession(hostId: String) = store.hasLiveSession(hostId)
    override fun select(tabId: String) = store.select(tabId)
    override fun close(tabId: String) = store.close(tabId)
    override fun closeAll(hostId: String) = store.closeAll(hostId)
    override fun setPinned(tabId: String, pinned: Boolean) = store.setPinned(tabId, pinned)
    override fun setFilter(filter: SharedArtifactsFilter) = store.setFilter(filter)
    override fun refresh(tabId: String) = store.refresh(tabId)
    override fun connectFiles(tabId: String) = store.connectFiles(tabId)
    override fun noteVisible(tabId: String?) = store.noteVisible(tabId)
    override fun noteOverviewVisible(owner: Any, visible: Boolean) = store.noteOverviewVisible(owner, visible)
    override fun webNavigationCommitted(tabId: String, url: String, target: SharedArtifactsTarget) = store.webNavigationCommitted(tabId, url, target)
    override fun titleLearned(tabId: String, title: String) = store.titleLearned(tabId, title)
    override fun canKeepAsRule(tabId: String) = store.canKeepAsRule(tabId)
    override fun keepAsRule(tabId: String) = store.keepAsRule(tabId)
    override val quickOpenHosts get() = store.quickOpenHosts
    override fun quickOpenSuggestions(input: String, currentHostId: String?) =
        store.quickOpenSuggestions(input, currentHostId)
    override fun prepareQuickOpenSuggestions(input: String, currentHostId: String?) =
        store.prepareQuickOpenSuggestions(input, currentHostId)
    override suspend fun quickOpen(input: String, currentHostId: String?, placement: ArtifactOpenPlacement) =
        store.quickOpen(input, currentHostId, placement)
    override fun reopenClosed() = store.reopenClosed()
    override fun openExternal(url: String, tab: SharedArtifactTab) = store.openExternal(url, tab)
    override suspend fun openDocumentLink(request: ArtifactOpenRequest, from: SharedArtifactTab) = store.openDocumentLink(request, from)
    override fun canLoadThroughHost(tabId: String, url: String, networkFailure: Boolean) = store.canLoadThroughHost(tabId, url, networkFailure)
    override fun loadThroughHost(tabId: String, url: String, networkFailure: Boolean) = store.loadThroughHost(tabId, url, networkFailure)
    override fun share(tabId: String) = store.share(tabId)
}

internal fun artifactTabAddress(tab: SharedArtifactTab): String = when (val target = tab.target) {
    is SharedArtifactsTarget.Page -> "${target.scheme}://localhost:${target.port}${target.path}"
    is SharedArtifactsTarget.Web -> if (tab.isExternal) tab.currentURL ?: target.url else target.url
    else -> target.path
}
