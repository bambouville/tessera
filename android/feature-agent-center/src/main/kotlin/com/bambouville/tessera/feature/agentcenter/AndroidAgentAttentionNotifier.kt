package com.bambouville.tessera.feature.agentcenter

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import androidx.core.content.ContextCompat
import com.bambouville.tessera.data.AndroidAgentMetadataRepository
import com.bambouville.tessera.data.AppPreferences
import java.util.UUID

/**
 * Android delivery adapter for shared attention snapshots. Only list display
 * metadata is used for optional details; terminal and transcript content never is.
 */
class AndroidAgentAttentionNotifier(
    private val context: Context,
    private val metadata: AndroidAgentMetadataRepository,
    private val preferences: () -> AppPreferences = { AppPreferences(agentCenterNotificationsEnabled = false) },
) {
    private val deliveredThreadKeys = linkedSetOf<String>()
    private val generations = AgentNotificationGenerations()
    private val revisions = mutableMapOf<String, Long>()

    internal fun incarnation(): Long = generations.current()
    fun shouldDeliver(detail: AgentThreadDetail): Boolean = deliveryAllowed(preferences(), detail.row.attention, detail.attentionReason)

    fun canPostNotifications(): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    suspend fun publish(detail: AgentThreadDetail, rowProvider: () -> AgentThreadRow = { detail.row }): Boolean =
        publish(detail, incarnation(), rowProvider)

    internal suspend fun publish(detail: AgentThreadDetail, incarnation: Long, rowProvider: () -> AgentThreadRow): Boolean {
        // Denied permission must not allocate durable routes, including when
        // publish is called directly rather than through the presenter.
        if (!canPostNotifications()) return false
        val revision = synchronized(generations) {
            if (generations.observe(incarnation, detail.row.key, detail.deliveryGeneration) != detail.deliveryGeneration) return false
            if (!shouldDeliver(detail)) { withdraw(detail.row.key); return false }
            revisions[detail.row.key] ?: 0L
        }
        // `deliveryGeneration` changes for each shared thread update and is
        // not an endpoint identity. The opaque route must instead carry the
        // exact currently-live SSH carrier generation checked at activation.
        val generation = detail.liveCarrierGenerationOrNull() ?: return false
        val token = UUID.randomUUID().toString().replace("-", "")
        val route = AgentNotificationRoute(token, generation)
        metadata.issueRoute(token, detail.row.key, generation, System.currentTimeMillis() + ROUTE_LIFETIME_MILLIS)
        fun fenceMatches() = synchronized(generations) {
            deliveryFenceMatches(shouldDeliver(detail), incarnation, generations.current(), detail.deliveryGeneration,
                generations.latest(detail.row.key), revision, revisions[detail.row.key] ?: 0L)
        }
        if (!fenceMatches()) return false
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.agent_notification_channel_name),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = context.getString(R.string.agent_notification_channel_description)
            },
        )
        val review = PendingIntent.getActivity(
            context,
            token.hashCode(),
            AgentNotificationContract.intent(context, route),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val prearmedReview = PendingIntent.getActivity(
            context,
            token.hashCode() xor 0x5a5a,
            AgentNotificationContract.intent(context, route, prearmedAnswer = true),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        // Resolve display metadata after route storage suspends; the event/fence remains the captured one.
        val row = rowProvider()
        val copy = text(detail.attentionReason, row,
            preferences().agentCenterNotifyDetailsEnabled) { resource, arguments ->
            if (arguments.isEmpty()) context.getString(resource) else context.getString(resource, *arguments)
        }
        val publicCopy = publicText(detail.attentionReason) { resource, arguments ->
            if (arguments.isEmpty()) context.getString(resource) else context.getString(resource, *arguments)
        }
        val publicVersion = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_more)
            .setContentTitle(publicCopy.title)
            .setContentText(publicCopy.body)
            .setStyle(Notification.BigTextStyle().bigText(publicCopy.body))
            .build()
        val notification = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_more)
            .setContentTitle(copy.title)
            .setContentText(copy.body)
            .setStyle(Notification.BigTextStyle().bigText(copy.body))
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(publicVersion)
            .setContentIntent(review)
            // This opens the app with a review hint only. It never sends a response.
            .addAction(
                Notification.Action.Builder(null, context.getString(R.string.agent_notification_review), prearmedReview)
                    .build(),
            )
            .setAutoCancel(true)
            // A distinct completion can replace an active notification and alert again.
            .setOnlyAlertOnce(detail.row.attention != "unreadCompletion" || detail.unreadCompletionKey == null)
            .build()
        return synchronized(generations) {
            if (!fenceMatches()) return@synchronized false
            manager.notify("agent:${detail.row.key}".hashCode(), notification)
            deliveredThreadKeys += detail.row.key
            true
        }
    }

    fun suppress(detail: AgentThreadDetail) = synchronized(generations) {
        val newest = generations.observe(generations.current(), detail.row.key, detail.deliveryGeneration)
        if (shouldWithdraw(newest, detail.deliveryGeneration)) withdraw(detail.row.key)
    }

    fun withdraw(threadKey: String) {
        synchronized(generations) {
            revisions.merge(threadKey, 1L, Long::plus)
            context.getSystemService(NotificationManager::class.java).cancel("agent:$threadKey".hashCode())
            deliveredThreadKeys -= threadKey
        }
    }

    fun withdrawAll() {
        synchronized(generations) {
            generations.reset()
            deliveredThreadKeys.toList().forEach(::withdraw)
            revisions.clear()
        }
    }

    companion object {
        const val CHANNEL_ID = "agent_attention"
        /** English source of `R.string.agent_notification_body`. */
        const val CONTENT_FREE_BODY = "Open Tessera to review."

        internal data class Text(val title: String?, val body: String)

        /** Public/locked copy always stays generic, regardless of the detail preference. */
        internal fun publicText(reason: String, localize: (Int, Array<out Any>) -> String): Text =
            Text(localize(titleResource(reason), emptyArray()), localize(R.string.agent_notification_body, emptyArray()))

        /** Pure builder: only generated/native/pinned titles may identify a session. */
        internal fun text(reason: String, row: AgentThreadRow, details: Boolean,
                          localize: (Int, Array<out Any>) -> String): Text {
            val safeProvider = boundedLabel(row.provider)
            if (!details || safeProvider.isEmpty()) return publicText(reason, localize)
            val safeSession = when (row.titleProvenance) {
                "generated", "native", "pinned" -> boundedLabel(row.title)
                else -> ""
            }
            val safeHost = boundedLabel(row.host)
            val resource = when (reason) {
                "input" -> when {
                    safeSession.isNotEmpty() && safeHost.isNotEmpty() -> R.string.agent_notification_input_session_host
                    safeSession.isNotEmpty() -> R.string.agent_notification_input_session
                    safeHost.isNotEmpty() -> R.string.agent_notification_input_host
                    else -> R.string.agent_notification_input_agent
                }
                "failed" -> when {
                    safeSession.isNotEmpty() && safeHost.isNotEmpty() -> R.string.agent_notification_failed_session_host
                    safeSession.isNotEmpty() -> R.string.agent_notification_failed_session
                    safeHost.isNotEmpty() -> R.string.agent_notification_failed_host
                    else -> R.string.agent_notification_failed_agent
                }
                else -> when {
                    safeSession.isNotEmpty() && safeHost.isNotEmpty() -> R.string.agent_notification_finished_session_host
                    safeSession.isNotEmpty() -> R.string.agent_notification_finished_session
                    safeHost.isNotEmpty() -> R.string.agent_notification_finished_host
                    else -> R.string.agent_notification_finished_agent
                }
            }
            val arguments = listOf(safeProvider) + listOf(safeSession, safeHost).filter { it.isNotEmpty() }
            return Text(null, localize(resource, arguments.toTypedArray()))
        }

        /** Mirrors Apple's scalar filter, whitespace normalization and 60-character ellipsis cap. */
        internal fun boundedLabel(value: String, maximumCharacters: Int = 60): String {
            val clean = buildString {
                value.codePoints().forEach { scalar ->
                    when {
                        scalar == 10 || scalar == 13 || scalar == 9 -> append(' ')
                        Character.isISOControl(scalar) || scalar in 0x202A..0x202E || scalar in 0x2066..0x2069 ||
                            scalar in listOf(0x061C, 0x200E, 0x200F) -> Unit
                        Character.isWhitespace(scalar) || Character.isSpaceChar(scalar) -> append(' ')
                        else -> appendCodePoint(scalar)
                    }
                }
            }.replace(Regex(" +"), " ").trim()
            val maximum = maximumCharacters.coerceIn(1, 180)
            // Extended grapheme clusters keep emoji and combining marks intact, as Swift Character does.
            val characters = Regex("\\X").findAll(clean).map { it.value }.toList()
            return if (characters.size <= maximum) clean else characters.take(maximum - 1).joinToString("") + "…"
        }

        /** A denied epoch remains eligible when permission is granted, but
         * never enters publish/route creation on each denied snapshot. */
        internal fun shouldAttemptDelivery(permissionGranted: Boolean, delivered: Boolean, inFlight: Boolean): Boolean =
            permissionGranted && !delivered && !inFlight

        internal fun shouldWithdraw(newestGeneration: Long?, incomingGeneration: Long): Boolean =
            newestGeneration == incomingGeneration

        internal fun deliveryFenceMatches(
            shouldDeliver: Boolean, capturedDisableRevision: Long, disableRevision: Long,
            generation: Long, observedGeneration: Long?, capturedRouteRevision: Long, routeRevision: Long,
        ): Boolean = shouldDeliver && capturedDisableRevision == disableRevision &&
            generation == observedGeneration && capturedRouteRevision == routeRevision

        internal fun titleResource(reason: String): Int = when (reason) {
            "input" -> R.string.agent_notification_needs_input
            "failed" -> R.string.agent_notification_failed
            else -> R.string.agent_notification_finished
        }

        internal fun deliveryAllowed(optedIn: Boolean, attention: String): Boolean =
            deliveryAllowed(AppPreferences(agentCenterNotificationsEnabled = optedIn), attention,
                if (attention == "needsYou") "input" else "finished")

        internal fun deliveryAllowed(preferences: AppPreferences, attention: String, reason: String): Boolean =
            preferences.agentCenterNotificationsEnabled && attention in ATTENTION_KINDS && when (reason) {
                "input" -> preferences.agentCenterNotifyInputEnabled
                "failed" -> preferences.agentCenterNotifyFailedEnabled
                else -> preferences.agentCenterNotifyFinishedEnabled
            }
        private const val ROUTE_LIFETIME_MILLIS = 24L * 60L * 60L * 1_000L
        private val ATTENTION_KINDS = setOf("needsYou", "unreadCompletion")
    }
}

/** A reset admits lower generations while rejecting work queued by the old runtime. */
internal class AgentNotificationGenerations {
    private var incarnation = 0L
    private val observed = mutableMapOf<String, Long>()

    @Synchronized fun current(): Long = incarnation
    @Synchronized fun latest(key: String): Long? = observed[key]

    @Synchronized fun observe(incarnation: Long, key: String, generation: Long): Long? {
        if (incarnation != this.incarnation) return null
        return observed.merge(key, generation, ::maxOf)
    }

    @Synchronized fun reset() {
        incarnation++
        observed.clear()
    }
}
