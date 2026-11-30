package com.bambouville.tessera.design

import androidx.compose.runtime.staticCompositionLocalOf

/** Capability shared by entry points. Looking up a repository must never connect. */
data class ChangesetLocation(val root: String, val branch: String, val count: Int, val directoryToken: String = root)
/** Opaque navigation token for a canonical Git root; display text is never used to address it. */
fun changesetDirectoryToken(bytes: ByteArray): String = "tessera-changeset:" + java.util.Base64.getEncoder().encodeToString(bytes)
/** A fresh not-yet-counted location (-1) keeps the count already shown for the same repository. */
fun ChangesetLocation.keepingKnownCount(previous: ChangesetLocation?): ChangesetLocation =
    if (count < 0 && previous != null && previous.root == root && previous.count >= 0) copy(count = previous.count) else this

interface ChangesetAccess {
    /** Passive retry identity; null is unavailable. Never connects or polls. */
    fun availability(hostId: String): kotlinx.coroutines.flow.Flow<String?> = kotlinx.coroutines.flow.flowOf("available")
    /** Emits repository membership before optional count work completes. */
    fun locateUpdates(hostId: String, directory: String): kotlinx.coroutines.flow.Flow<ChangesetLocation?> =
        kotlinx.coroutines.flow.flow { emit(locate(hostId, directory)) }
    suspend fun locate(hostId: String, directory: String): ChangesetLocation?
    fun open(hostId: String, directory: String, file: String? = null, agentId: String? = null)
}
val LocalChangesetAccess = staticCompositionLocalOf<ChangesetAccess?> { null }

/** Delivery evidence for the exact review action; only NotDelivered permits an ordinary retry. */
enum class ChangesetReviewDelivery { Delivered, NotDelivered, Unconfirmed }
