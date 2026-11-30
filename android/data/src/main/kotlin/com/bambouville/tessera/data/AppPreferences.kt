package com.bambouville.tessera.data

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.floatPreferencesKey
import androidx.datastore.preferences.core.intPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

private val Context.tesseraPreferences by preferencesDataStore(name = "tessera_preferences")

const val AutomaticTerminalThemeId = "system"

/** Matches iOS `RemoteFilesConstants.defaultReaperDays` and the files module's default. */
const val DefaultFilesReaperDays = 7
private const val MaxFilesReaperDays = 365

private val TerminalThemeIds = setOf(AutomaticTerminalThemeId, "void", "graphite", "amber", "paper", "dracula", "nord")

data class AppPreferences(
    val terminalTextSizeSp: Int = 13,
    /**
     * Selected terminal typeface, as a `TerminalFontCatalog` id (the `design`
     * module owns the catalog, and `SharedAssets/fonts/font/<id>.ttf` is the
     * file iOS ships too). Stored raw and normalized at the point of use via
     * `TerminalFontCatalog.resolve`, so an id from a newer build — or one
     * arriving over the cross-device manifest — degrades to the default face
     * instead of being rejected here.
     */
    val terminalFontId: String = "jetbrains_mono",
    val scrollbackLines: Int = 10_000,
    val resizeTerminalWithKeyboard: Boolean = false,
    /** Terminal palette selection; a separately stored background picture can sit behind it. */
    val terminalThemeId: String = AutomaticTerminalThemeId,
    val terminalCursorStyle: String = "block",
    val terminalCursorBlink: Boolean = true,
    val terminalBackgroundUsesImage: Boolean = false,
    val terminalBackgroundImageId: String? = null,
    val terminalBackgroundDim: Float = 0.5f,
    val terminalBackgroundBlur: Int = 0,
    val terminalBackgroundFillMode: String = "fill",
    val smoothScrollingEnabled: Boolean = true,
    val smoothScrollingSpeed: Float = 0.5f,
    val programStatusEnabled: Boolean = true,
    /**
     * Raw stored accessory-bar slot IDs, or null when the user has never
     * edited the row. Resolve through [AccessoryBarKey.resolve]: the shared
     * codec is what turns null into the platform default, keeps a stored empty
     * row empty, and migrates legacy Android IDs. Storing the raw list keeps
     * that distinction intact all the way to the point of use.
     */
    val accessoryBarKeys: List<String>? = null,
    /**
     * How long an accessory-bar modifier stays armed: `oneShot` (the default,
     * matching iOS) applies it to exactly one key, `sticky` keeps it until it
     * is tapped off. Wire values of Swift `ModifierBehaviorMode`.
     */
    val modifierBehavior: String = "oneShot",
    /**
     * How a chord is written on screen: `glyph` (⌃C, the iOS default) or
     * `words` (ctrl-c). Display only — wire values of Swift `KeyChordNotation`.
     */
    val modifierNotation: String = "glyph",
    /** Audible terminal BEL feedback. Kept separate from Android notification-channel sound. */
    val bellSoundEnabled: Boolean = false,
    /** Highlight an off-screen session/window after a terminal BEL. */
    val bellVisualEnabled: Boolean = true,
    /** Post a silent local notification when a terminal BEL arrives in the background. */
    val bellNotificationEnabled: Boolean = true,
    /** Days a pasted or temporary upload survives on a host before the reaper deletes it on connect; 0 is off. */
    val filesReaperDays: Int = DefaultFilesReaperDays,
    val reconnectOnLaunch: Boolean = false,
    val appLockEnabled: Boolean = false,
    val agentCenterEnabled: Boolean = true,
    /**
     * Device-local opt-in, off by default: hide Tessera's content from Recents
     * previews (and, while Agent Center is visible, from screenshots and screen
     * sharing). Read [hidesContentInAppSwitcher], which app lock forces on.
     */
    val hideContentInAppSwitcher: Boolean = false,
    /** On unless explicitly disabled; OS notification permission remains separate. */
    val agentCenterNotificationsEnabled: Boolean = true,
    val agentCenterNotifyInputEnabled: Boolean = true,
    val agentCenterNotifyFinishedEnabled: Boolean = true,
    val agentCenterNotifyFailedEnabled: Boolean = true,
    val agentCenterNotifyDetailsEnabled: Boolean = true,

    /** Device-local automatic OS-prompt receipt, excluded from setup export. */
    val agentNotificationPermissionAutoAsked: Boolean = false,
    /** Device-local onboarding receipts; deliberately absent from the pairing export allow-list. */
    val hasSeenWelcome: Boolean = false,
    val lastSeenWhatsNewVersion: String? = null,
) {
    /**
     * Effective app-switcher privacy, aligned with iOS `AppSwitcherPrivacyPolicy`.
     * App lock only locks in `onStop`, after the Recents snapshot can already be
     * taken, so a locked app would otherwise still show its last content there.
     */
    val hidesContentInAppSwitcher: Boolean
        get() = hideContentInAppSwitcher || appLockEnabled
}

class AndroidAppPreferences internal constructor(private val store: DataStore<Preferences>) {
    constructor(context: Context) : this(context.tesseraPreferences)

    val values: Flow<AppPreferences> = store.data.map { preferences ->
        AppPreferences(
            terminalTextSizeSp = (preferences[TerminalTextSize] ?: 13).coerceIn(8, 40),
            terminalFontId = preferences[TerminalFontId] ?: "jetbrains_mono",
            scrollbackLines = (preferences[ScrollbackLines] ?: 10_000).coerceIn(1_000, 50_000),
            resizeTerminalWithKeyboard = preferences[ResizeTerminalWithKeyboard] ?: false,
            terminalThemeId = knownTerminalTheme(preferences[TerminalThemeId]),
            terminalCursorStyle = knownTerminalCursorStyle(preferences[TerminalCursorStyle]),
            terminalCursorBlink = preferences[TerminalCursorBlink] ?: true,
            terminalBackgroundUsesImage = preferences[TerminalBackgroundUsesImage] ?: false,
            terminalBackgroundImageId = preferences[TerminalBackgroundImageId],
            terminalBackgroundDim = (preferences[TerminalBackgroundDim] ?: 0.5f).coerceIn(0f, 0.85f),
            terminalBackgroundBlur = (preferences[TerminalBackgroundBlur] ?: 0).coerceIn(0, 24),
            terminalBackgroundFillMode = knownBackgroundFillMode(preferences[TerminalBackgroundFillMode]),
            smoothScrollingEnabled = preferences[SmoothScrollingEnabled] ?: true,
            smoothScrollingSpeed = (preferences[SmoothScrollingSpeed] ?: 0.5f).coerceIn(0.15f, 1.25f),
            programStatusEnabled = preferences[ProgramStatusEnabled] ?: true,
            accessoryBarKeys = preferences[AccessoryBarKeys]?.let(::decodeAccessoryBarSlots),
            modifierBehavior = knownModifierBehavior(preferences[ModifierBehavior]),
            modifierNotation = knownModifierNotation(preferences[ModifierNotation]),
            bellSoundEnabled = preferences[BellSoundEnabled] ?: false,
            bellVisualEnabled = preferences[BellVisualEnabled] ?: true,
            bellNotificationEnabled = preferences[BellNotificationEnabled] ?: true,
            filesReaperDays = (preferences[FilesReaperDays] ?: DefaultFilesReaperDays).coerceIn(0, MaxFilesReaperDays),
            reconnectOnLaunch = preferences[ReconnectOnLaunch] ?: false,
            appLockEnabled = preferences[AppLockEnabled] ?: false,
            // Absent means never touched: those users get Agent Center. An
            // explicit off is stored and kept.
            agentCenterEnabled = preferences[AgentCenterEnabled] ?: true,
            // Absent means never touched: those users get the OFF default. An
            // explicit choice made under the old Agent Center toggle is kept.
            hideContentInAppSwitcher = preferences[HideContentInAppSwitcher] ?: false,
            agentCenterNotificationsEnabled = preferences[AgentCenterNotificationsEnabled] ?: true,
            agentCenterNotifyInputEnabled = preferences[AgentCenterNotifyInputEnabled] ?: true,
            agentCenterNotifyFinishedEnabled = preferences[AgentCenterNotifyFinishedEnabled] ?: true,
            agentCenterNotifyFailedEnabled = preferences[AgentCenterNotifyFailedEnabled] ?: true,
            agentCenterNotifyDetailsEnabled = preferences[AgentCenterNotifyDetailsEnabled] ?: true,

            agentNotificationPermissionAutoAsked = preferences[AgentNotificationPermissionAutoAsked] ?: false,
            hasSeenWelcome = preferences[HasSeenWelcome] ?: false,
            lastSeenWhatsNewVersion = preferences[LastSeenWhatsNewVersion],
        )
    }

    suspend fun updateTerminalTextSize(sizeSp: Int) {
        require(sizeSp in 8..40)
        store.edit { it[TerminalTextSize] = sizeSp }
    }

    /**
     * No allow-list check, unlike the theme id: the font catalog resolves
     * unknown ids to the default at the point of use, which is what lets a
     * manifest from a device on a newer build round-trip without failing.
     */
    suspend fun updateTerminalFontId(id: String) {
        require(id.isNotEmpty())
        store.edit { it[TerminalFontId] = id }
    }

    suspend fun updateScrollbackLines(lines: Int) {
        require(lines in 1_000..50_000)
        store.edit { it[ScrollbackLines] = lines }
    }

    suspend fun updateFilesReaperDays(days: Int) {
        require(days in 0..MaxFilesReaperDays)
        store.edit { it[FilesReaperDays] = days }
    }

    suspend fun updateReconnectOnLaunch(enabled: Boolean) {
        store.edit { it[ReconnectOnLaunch] = enabled }
    }

    suspend fun updateResizeTerminalWithKeyboard(enabled: Boolean) {
        store.edit { it[ResizeTerminalWithKeyboard] = enabled }
    }

    suspend fun updateTerminalThemeId(id: String) {
        require(id in TerminalThemeIds)
        store.edit { it[TerminalThemeId] = id }
    }

    suspend fun updateTerminalCursorStyle(style: String) {
        require(style in TerminalCursorStyles)
        store.edit { it[TerminalCursorStyle] = style }
    }

    suspend fun updateTerminalCursorBlink(enabled: Boolean) {
        store.edit { it[TerminalCursorBlink] = enabled }
    }

    suspend fun updateTerminalBackgroundUsesImage(enabled: Boolean) {
        store.edit { it[TerminalBackgroundUsesImage] = enabled }
    }

    suspend fun updateTerminalBackgroundImageId(imageId: String?) {
        store.edit {
            if (imageId == null) it.remove(TerminalBackgroundImageId) else it[TerminalBackgroundImageId] = imageId
        }
    }

    suspend fun updateTerminalBackgroundDim(dim: Float) {
        require(dim in 0f..0.85f)
        store.edit { it[TerminalBackgroundDim] = dim }
    }

    suspend fun updateTerminalBackgroundBlur(blur: Int) {
        require(blur in 0..24)
        store.edit { it[TerminalBackgroundBlur] = blur }
    }

    suspend fun updateTerminalBackgroundFillMode(mode: String) {
        require(mode in BackgroundFillModes)
        store.edit { it[TerminalBackgroundFillMode] = mode }
    }

    suspend fun updateSmoothScrollingEnabled(enabled: Boolean) {
        store.edit { it[SmoothScrollingEnabled] = enabled }
    }

    suspend fun updateSmoothScrollingSpeed(speed: Float) {
        require(speed in 0.15f..1.25f)
        store.edit { it[SmoothScrollingSpeed] = speed }
    }

    suspend fun updateProgramStatusEnabled(enabled: Boolean) {
        store.edit { it[ProgramStatusEnabled] = enabled }
    }

    /**
     * Stores canonical catalog slot IDs verbatim, including an empty row — the
     * editor already works in [AccessoryBarKey]s, and the shared codec drops
     * anything it does not recognise on the way back out.
     */
    suspend fun updateAccessoryBarKeys(keys: List<String>) {
        store.edit { it[AccessoryBarKeys] = keys.joinToString("|") }
    }

    suspend fun updateModifierBehavior(value: String) {
        require(value in ModifierBehaviors)
        store.edit { it[ModifierBehavior] = value }
    }

    suspend fun updateModifierNotation(value: String) {
        require(value in ModifierNotations)
        store.edit { it[ModifierNotation] = value }
    }

    suspend fun updateBellSoundEnabled(enabled: Boolean) {
        store.edit { it[BellSoundEnabled] = enabled }
    }

    suspend fun updateBellVisualEnabled(enabled: Boolean) {
        store.edit { it[BellVisualEnabled] = enabled }
    }

    suspend fun updateBellNotificationEnabled(enabled: Boolean) {
        store.edit { it[BellNotificationEnabled] = enabled }
    }

    suspend fun updateAppLockEnabled(enabled: Boolean) {
        store.edit { it[AppLockEnabled] = enabled }
    }

    suspend fun updateAgentCenterEnabled(enabled: Boolean) {
        store.edit { it[AgentCenterEnabled] = enabled }
    }

    suspend fun updateHideContentInAppSwitcher(enabled: Boolean) {
        store.edit { it[HideContentInAppSwitcher] = enabled }
    }

    suspend fun updateAgentCenterNotificationsEnabled(enabled: Boolean) {
        store.edit { it[AgentCenterNotificationsEnabled] = enabled }
    }

    suspend fun updateAgentCenterNotifyInputEnabled(enabled: Boolean) {
        store.edit { it[AgentCenterNotifyInputEnabled] = enabled }
    }

    suspend fun updateAgentCenterNotifyFinishedEnabled(enabled: Boolean) {
        store.edit { it[AgentCenterNotifyFinishedEnabled] = enabled }
    }

    suspend fun updateAgentCenterNotifyFailedEnabled(enabled: Boolean) {
        store.edit { it[AgentCenterNotifyFailedEnabled] = enabled }
    }

    suspend fun updateAgentCenterNotifyDetailsEnabled(enabled: Boolean) {
        store.edit { it[AgentCenterNotifyDetailsEnabled] = enabled }
    }

    /** Persist before launching the Activity prompt; concurrent collectors can claim only once. */
    suspend fun claimAgentNotificationPermissionAutoAsk(): Boolean {
        var claimed = false
        store.edit {
            if (it[AgentNotificationPermissionAutoAsked] != true) {
                it[AgentNotificationPermissionAutoAsked] = true
                claimed = true
            }
        }
        return claimed
    }

    suspend fun updateHasSeenWelcome(seen: Boolean) {
        store.edit { it[HasSeenWelcome] = seen }
    }

    suspend fun updateLastSeenWhatsNewVersion(version: String) {
        store.edit { it[LastSeenWhatsNewVersion] = version }
    }

    /** One durable receipt: a completed welcome must never trigger the update card next launch. */
    suspend fun updateOnboardingSeen(version: String) {
        store.edit {
            it[HasSeenWelcome] = true
            it[LastSeenWhatsNewVersion] = version
        }
    }

    private companion object {
        val TerminalTextSize = intPreferencesKey("terminal_text_size_sp")
        val TerminalFontId = stringPreferencesKey("terminal_font_id")
        val ScrollbackLines = intPreferencesKey("terminal_scrollback_lines")
        val ResizeTerminalWithKeyboard = booleanPreferencesKey("resize_terminal_with_keyboard")
        val TerminalThemeId = stringPreferencesKey("terminal_theme_id")
        val TerminalCursorStyle = stringPreferencesKey("terminal_cursor_style")
        val TerminalCursorBlink = booleanPreferencesKey("terminal_cursor_blink")
        val TerminalBackgroundUsesImage = booleanPreferencesKey("terminal_background_uses_image")
        val TerminalBackgroundImageId = stringPreferencesKey("terminal_background_image_id")
        val TerminalBackgroundDim = floatPreferencesKey("terminal_background_dim")
        val TerminalBackgroundBlur = intPreferencesKey("terminal_background_blur")
        val TerminalBackgroundFillMode = stringPreferencesKey("terminal_background_fill_mode")
        val SmoothScrollingEnabled = booleanPreferencesKey("smooth_scrolling_enabled")
        val SmoothScrollingSpeed = floatPreferencesKey("smooth_scrolling_speed")
        val ProgramStatusEnabled = booleanPreferencesKey("program_status_enabled")
        val AccessoryBarKeys = stringPreferencesKey("accessory_bar_keys")
        val ModifierBehavior = stringPreferencesKey("modifier_behavior")
        val ModifierNotation = stringPreferencesKey("modifier_notation")
        val BellSoundEnabled = booleanPreferencesKey("bell_sound_enabled")
        val BellVisualEnabled = booleanPreferencesKey("bell_visual_enabled")
        val BellNotificationEnabled = booleanPreferencesKey("bell_notification_enabled")
        val ReconnectOnLaunch = booleanPreferencesKey("reconnect_on_launch")
        val FilesReaperDays = intPreferencesKey("files_reaper_days")
        val AppLockEnabled = booleanPreferencesKey("app_lock_enabled")
        /** Historical key from the Agent Center-only capture toggle; kept so explicit choices survive. */
        val HideContentInAppSwitcher = booleanPreferencesKey("agent_center_capture_protection_enabled")
        val AgentCenterEnabled = booleanPreferencesKey("agent_center_enabled")
        val AgentCenterNotifyInputEnabled = booleanPreferencesKey("agent_center_notify_input_enabled")
        val AgentCenterNotifyFinishedEnabled = booleanPreferencesKey("agent_center_notify_finished_enabled")
        val AgentCenterNotifyFailedEnabled = booleanPreferencesKey("agent_center_notify_failed_enabled")
        val AgentCenterNotifyDetailsEnabled = booleanPreferencesKey("agent_center_notify_details_enabled")
        val AgentCenterNotificationsEnabled = booleanPreferencesKey("agent_center_notifications_enabled")
        val AgentNotificationPermissionAutoAsked = booleanPreferencesKey("agent_notification_permission_auto_asked")
        // The entire DataStore is excluded from Android backup/device transfer;
        // continuity exports only explicitly listed portable settings.
        val HasSeenWelcome = booleanPreferencesKey("has_seen_welcome")
        val LastSeenWhatsNewVersion = stringPreferencesKey("last_seen_whats_new_version")
        val TerminalCursorStyles = setOf("block", "bar", "underline")
        val BackgroundFillModes = setOf("fill", "fit")
        val ModifierBehaviors = setOf("oneShot", "sticky")
        val ModifierNotations = setOf("glyph", "words")

        /**
         * The `|` join is this store's own encoding, so an empty string is a
         * stored empty row rather than a row holding one blank slot. Absence
         * of the key entirely is the separate "never edited" case and is
         * carried as null.
         */
        fun decodeAccessoryBarSlots(value: String): List<String> =
            if (value.isEmpty()) emptyList() else value.split('|')

        fun knownModifierBehavior(value: String?): String =
            value?.takeIf { it in ModifierBehaviors } ?: "oneShot"
        fun knownModifierNotation(value: String?): String =
            value?.takeIf { it in ModifierNotations } ?: "glyph"

        fun knownTerminalCursorStyle(value: String?): String =
            value?.takeIf { it in TerminalCursorStyles } ?: "block"
        fun knownBackgroundFillMode(value: String?): String =
            value?.takeIf { it in BackgroundFillModes } ?: "fill"
    }
}

fun knownTerminalTheme(value: String?): String =
    value?.takeIf { it in TerminalThemeIds } ?: AutomaticTerminalThemeId

fun resolvedTerminalThemeId(selection: String, systemDark: Boolean): String =
    if (selection == AutomaticTerminalThemeId) {
        if (systemDark) "void" else "paper"
    } else selection
