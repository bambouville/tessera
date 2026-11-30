package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.snapshots.SnapshotStateMap
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import com.bambouville.tessera.core.bridge.SharedArtifactsTarget
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactRetainedWebPage
import com.bambouville.tessera.feature.artifacts.viewers.ArtifactSftpInterceptor
import com.bambouville.tessera.feature.artifacts.viewers.artifactWebViewOrigin

internal class ArtifactReadingPlace(val target: SharedArtifactsTarget? = null) {
    private var retainedScroll: ScrollState? = null
    private var retainedList: LazyListState? = null
    val scroll: ScrollState get() = retainedScroll ?: seedScroll(ScrollState(0))
    val list: LazyListState get() = retainedList ?: seedList(LazyListState())
    fun seedScroll(value: ScrollState): ScrollState = retainedScroll ?: value.also { retainedScroll = it }
    fun seedList(value: LazyListState): LazyListState = retainedList ?: value.also { retainedList = it }
    private var pdfIdentity: Pair<String, Long>? = null
    private var retainedPdfRatios = mutableStateMapOf<Int, Float>()
    // Intrinsic proportions survive width changes; one float per source page.
    // Reload/source changes replace the map; closing the tab clears the place.
    fun pdfRatios(file: String, reload: Long, width: Int): SnapshotStateMap<Int, Float> {
        require(width > 0)
        val identity = file to reload
        if (identity != pdfIdentity) {
            pdfIdentity = identity
            retainedPdfRatios = mutableStateMapOf()
        }
        return retainedPdfRatios
    }
    private var imageIdentity: Pair<String, Long>? = null
    private var retainedImageRatios = mutableStateMapOf<String, Float>()
    // Only the current document's at-most32 staged images, never pixels.
    fun imageRatios(file: String, reload: Long): SnapshotStateMap<String, Float> {
        val identity = file to reload
        if (identity != imageIdentity) {
            imageIdentity = identity
            retainedImageRatios = mutableStateMapOf()
        }
        return retainedImageRatios
    }
    var pdfPosition: ArtifactPdfPosition? = null
    var pdfRestoring = false
    fun capturePdfPosition(list: LazyListState) {
        val row = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == list.firstVisibleItemIndex } ?: return
        pdfPosition = ArtifactPdfPosition(row.index, list.firstVisibleItemScrollOffset.toFloat() / row.size.coerceAtLeast(1))
    }
    fun pdfReader(fallback: LazyListState): ArtifactPdfReader {
        if (!pdfRestoring) retainedList?.let(::capturePdfPosition)
        val position = pdfPosition
        pdfRestoring = position != null
        // Never measure an old pixel offset against a differently sized row.
        val list = if (position == null) fallback else LazyListState(position.index, 0)
        retainedList = list
        return ArtifactPdfReader(list, position)
    }
    var sourceURL: String? = null
    var sourceNavigation = 0L
    var address: String? = null
    var webXNativePx = 0
    var webYNativePx = 0
}

internal val LocalArtifactReadingPlace = staticCompositionLocalOf<ArtifactReadingPlace?> { null }

/** Owned by the browser store, independently of a section's composition. */
internal class ArtifactBrowserReadingStore {
    private val places = mutableMapOf<String, ArtifactReadingPlace>()
    private val commentModes = mutableStateMapOf<String, Boolean>()
    fun commentMode(id: String): Boolean = commentModes[id] ?: false
    fun setCommentMode(id: String, enabled: Boolean) { commentModes[id] = enabled }

    private val pages = ArtifactPageRetention<ArtifactRetainedWebPage> { page ->
        val place = places[page.tabId] ?: place(page.tabId)
        val snapshot = page.readingPlaceNativePx()
        place.address = snapshot.address
        place.webXNativePx = snapshot.xNativePx
        place.webYNativePx = snapshot.yNativePx
        page.discard()
    }

    fun retainedPage(id: String) = pages.get(id)

    fun place(id: String, target: SharedArtifactsTarget? = null): ArtifactReadingPlace {
        val current = places[id]
        if (current != null && current.target == target) return current
        return ArtifactReadingPlace(target).also { places[id] = it }
    }

    fun page(id: String, hostId: String, url: String, interceptor: ArtifactSftpInterceptor?, navigation: Long, external: Boolean = false, committedUrl: String? = null,
        onCommittedUrl: (String) -> Unit = {}): ArtifactRetainedWebPage {
        val place = places[id] ?: place(id)
        val restores = place.sourceURL == url && place.sourceNavigation == navigation
        place.sourceURL = url
        place.sourceNavigation = navigation
        val existing = pages.get(id)
        if (existing != null && existing.isExternal == external && existing.hostId == hostId &&
            (external || artifactWebViewOrigin(existing.initialUrl) == artifactWebViewOrigin(url)) && existing.sourceInterceptor === interceptor) {
            existing.onCommittedUrl = onCommittedUrl
            existing.noteSubmittedAddress(url)
            return existing
        }
        pages.remove(id)
        // A cached copy serves only its root page: a remembered sibling page
        // would load as an error, so it reopens at the root.
        val rootOnly = interceptor?.isCachedCopy == true
        if (!restores || !external && place.address?.let { artifactWebViewOrigin(it) != artifactWebViewOrigin(url) } == true ||
            rootOnly && place.address?.let { it != url } == true) {
            place.address = null; place.webXNativePx = 0; place.webYNativePx = 0
        }
        return ArtifactRetainedWebPage(id, hostId, url, interceptor, navigation,
            place.address?.takeIf { restores } ?: committedUrl?.takeIf {
                (external || artifactWebViewOrigin(it) == artifactWebViewOrigin(url)) && (!rootOnly || it == url)
            } ?: url,
            place.webXNativePx, place.webYNativePx, isExternal = external).also {
                it.onCommittedUrl = onCommittedUrl
                pages.put(id, it)
            }
    }

    fun show(id: String?) {
        pages.show(id)
        pages.ids.forEach { pages.get(it)?.setActive(it == id) }
    }
    fun hide() { pages.hide(); pages.ids.forEach { pages.get(it)?.setActive(false) } }
    fun trim() = pages.trim()
    fun remove(id: String) { pages.remove(id); places.remove(id); commentModes.remove(id) }
    fun invalidate(id: String) = pages.remove(id)
    fun reconcile(ids: Set<String>, content: (String) -> ArtifactContent) {
        (places.keys - ids - "overview").toList().forEach(::remove)
        pages.ids.forEach { id ->
            if (id !in ids) remove(id)
            else when (val value = content(id)) {
                is ArtifactContent.ExternalPage -> if (pages.get(id)?.isExternal != true) invalidate(id)
                is ArtifactContent.ServedPage -> if (pages.get(id)?.sourceInterceptor !== value.interceptor) invalidate(id)
                is ArtifactContent.ForwardedPage -> if (pages.get(id)?.initialUrl?.let(::artifactWebViewOrigin) != artifactWebViewOrigin(value.url)) invalidate(id)
                ArtifactContent.Loading -> if (pages.get(id)?.sourceInterceptor == null) invalidate(id)
                else -> invalidate(id)
            }
        }
    }
}

/** Register the live holder object with the Activity's saveable registry too.
 * An existing process holder wins; a fresh holder adopts the restored value. */
@Composable
internal fun rememberArtifactScrollState(): ScrollState {
    val place = LocalArtifactReadingPlace.current
    val saver = remember(place) { Saver<ScrollState, Int>(
        save = { (place?.scroll ?: it).value },
        restore = { value -> place?.seedScroll(ScrollState(value)) ?: ScrollState(value) },
    ) }
    val saved = rememberSaveable(place, saver = saver) { place?.scroll ?: ScrollState(0) }
    return place?.seedScroll(saved) ?: saved
}

@Composable
internal fun rememberArtifactListState(place: ArtifactReadingPlace? = LocalArtifactReadingPlace.current): LazyListState {
    val saver = remember(place) { Saver<LazyListState, List<Int>>(
        save = { value -> (place?.list ?: value).let { listOf(it.firstVisibleItemIndex, it.firstVisibleItemScrollOffset) } },
        restore = { value -> LazyListState(value[0], value[1]).let { place?.seedList(it) ?: it } },
    ) }
    val saved = rememberSaveable(place, saver = saver) { place?.list ?: LazyListState() }
    return place?.seedList(saved) ?: saved
}

internal data class ArtifactPdfPosition(val index: Int, val fraction: Float) {
    fun offset(size: Int) = (fraction * size).toInt().coerceIn(0, (size - 1).coerceAtLeast(0))
}
internal data class ArtifactPdfReader(val list: LazyListState, val position: ArtifactPdfPosition?)

@Composable
internal fun rememberArtifactPdfPlace(file: String): ArtifactReadingPlace {
    val provided = LocalArtifactReadingPlace.current
    val place = provided ?: remember(file) { ArtifactReadingPlace() }
    val saver = remember(place) { Saver<ArtifactReadingPlace, List<Float>>(
        save = { it.pdfPosition?.let { position -> listOf(position.index.toFloat(), position.fraction) } ?: emptyList() },
        restore = { saved ->
            if (place.pdfPosition == null && saved.size == 2) place.pdfPosition = ArtifactPdfPosition(saved[0].toInt(), saved[1])
            place
        },
    ) }
    rememberSaveable(place, saver = saver) { place }
    return place
}
