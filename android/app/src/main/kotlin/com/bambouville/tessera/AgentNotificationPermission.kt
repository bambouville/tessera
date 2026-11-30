package com.bambouville.tessera

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.bambouville.tessera.data.AppPreferences
import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch

internal enum class AgentNotificationPermissionTrigger { None, FirstAgent, AgentsTab }

internal fun shouldAutomaticallyAskAgentNotifications(
    enabled: Boolean,
    notificationsEnabled: Boolean,
    permissionGranted: Boolean,
    permissionPreviouslyDenied: Boolean,
    alreadyAutoAsked: Boolean,
    appActive: Boolean,
    blockingUIVisible: Boolean,
    trigger: AgentNotificationPermissionTrigger,
): Boolean = enabled && notificationsEnabled && !permissionGranted && !permissionPreviouslyDenied && !alreadyAutoAsked &&
    appActive && !blockingUIVisible && trigger != AgentNotificationPermissionTrigger.None

/** Owned by AgentSessionViewModel so a disk write/reservation survives Activity recreation. */
internal class AgentNotificationPermissionRequestState(val scope: CoroutineScope) {
    var pendingTrigger by mutableStateOf(AgentNotificationPermissionTrigger.None)
    var claiming by mutableStateOf(false)
    var reserved by mutableStateOf(false)
    var finished by mutableStateOf(false)
}

/** Explicit Settings requests consume the automatic receipt but can still ask again. */
internal suspend fun requestAgentNotificationsExplicitly(
    claimAutoAsk: suspend () -> Boolean,
    requestPermission: () -> Unit,
) {
    try {
        claimAutoAsk()
    } catch (_: IOException) {
        // The user asked explicitly; a failed receipt write must not block or crash the request.
    }
    requestPermission()
}

/** Only the Activity supplies the launcher. No presenter/background component asks the OS. */
@Composable
internal fun AgentNotificationPermissionEffect(
    preferences: AppPreferences?,
    permissionGranted: Boolean,
    permissionPreviouslyDenied: Boolean,
    appActive: Boolean,
    blockingUIVisible: Boolean,
    trigger: AgentNotificationPermissionTrigger,
    claimAutoAsk: suspend () -> Boolean,
    requestPermission: () -> Unit,
    requestState: AgentNotificationPermissionRequestState,
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var resumed by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ ->
            resumed = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    // Dialogs, modal sheets and external system pickers remove Activity window
    // focus. The IME does not: the native permission dialog owns its layout.
    val windowFocused = LocalWindowInfo.current.isWindowFocused
    LaunchedEffect(trigger) {
        if (trigger != AgentNotificationPermissionTrigger.None) requestState.pendingTrigger = trigger
    }
    val eligible = shouldAutomaticallyAskAgentNotifications(
        enabled = preferences?.agentCenterEnabled == true,
        notificationsEnabled = preferences?.agentCenterNotificationsEnabled == true,
        permissionGranted = permissionGranted,
        permissionPreviouslyDenied = permissionPreviouslyDenied,
        alreadyAutoAsked = requestState.finished || (preferences?.agentNotificationPermissionAutoAsked == true && !requestState.reserved),
        appActive = appActive && resumed,
        blockingUIVisible = blockingUIVisible || !windowFocused,
        trigger = requestState.pendingTrigger,
    )
    val latestEligible by rememberUpdatedState(eligible)
    val latestRequest by rememberUpdatedState(requestPermission)
    LaunchedEffect(eligible, requestState.reserved) {
        if (!eligible) return@LaunchedEffect
        if (!requestState.reserved && !requestState.claiming) {
            requestState.claiming = true
            // The ViewModel owns this write. A replacement Activity observes
            // its completed reservation and supplies its own current launcher.
            requestState.scope.launch(start = CoroutineStart.UNDISPATCHED) {
                try {
                    requestState.reserved = claimAutoAsk()
                } catch (_: IOException) {
                    // No receipt means no prompt; a later eligibility edge can retry.
                } finally {
                    requestState.claiming = false
                }
            }
        }
        if (requestState.reserved && latestEligible) {
            requestState.finished = true
            requestState.reserved = false
            latestRequest()
        }
    }
}
