package com.bambouville.tessera.feature.session

import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.Canvas
import androidx.compose.material3.Icon
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.bambouville.tessera.core.bridge.SharedPaneThreadChip
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.tesseraSystemAnimationsRemoved
import kotlinx.coroutines.isActive

@Composable
internal fun rememberPaneChipReducedMotion(): Boolean {
    val context = LocalContext.current
    var removed by remember(context) { mutableStateOf(tesseraSystemAnimationsRemoved(context)) }
    DisposableEffect(context) {
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) { removed = tesseraSystemAnimationsRemoved(context) }
        }
        context.contentResolver.registerContentObserver(
            Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE), false, observer)
        removed = tesseraSystemAnimationsRemoved(context)
        onDispose { context.contentResolver.unregisterContentObserver(observer) }
    }
    return removed
}

@Composable
internal fun rememberPaneChipActive(visible: Boolean): Boolean {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var active by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ -> active = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    return visible && active
}

@Composable
internal fun paneThreadToneColor(tone: String?): androidx.compose.ui.graphics.Color {
    val tokens = LocalTesseraTokens.current
    return when (tone) {
        "green" -> tokens.green
        "amber" -> tokens.amber
        "red" -> tokens.red
        else -> tokens.fgMuted
    }
}

@Composable
internal fun paneThreadStateWords(state: String): String = stringResource(when (state) {
        "working" -> R.string.program_status_working
        "finished" -> R.string.program_status_finished
        "needsYou" -> R.string.pane_thread_needs_you
        "failed" -> R.string.program_status_failed
        else -> R.string.pane_thread_idle
    })

@Composable
internal fun paneThreadStateLabel(state: String, provider: String): String =
    stringResource(R.string.pane_thread_state_label, provider, paneThreadStateWords(state))

/** Animation reads opacity in a graphics layer, never in the session bar's composition. */
@Composable
internal fun PaneThreadGlyph(chip: SharedPaneThreadChip.Presentation, provider: String, glyphSize: Dp = 21.dp) {
    val tint = paneThreadToneColor(chip.glyphTone)
    val label = paneThreadStateLabel(chip.state ?: "idle", provider)
    val alpha = remember { Animatable(1f) }
    LaunchedEffect(chip.breathes) {
        alpha.snapTo(1f)
        if (chip.breathes) while (isActive) {
            alpha.animateTo(0.35f, tween(1150))
            alpha.animateTo(1f, tween(1150))
        }
    }
    Box(Modifier.size(glyphSize), contentAlignment = Alignment.Center) {
        Icon(TesseraIcons.Agents, contentDescription = label, tint = tint,
            modifier = Modifier.size(glyphSize).testTag("pane-thread-sparkle").graphicsLayer { this.alpha = alpha.value })
        if (chip.workingMark) Canvas(Modifier.size(14.dp, 4.dp).align(Alignment.Center).offset(y = glyphSize / 2f + 2.5.dp).testTag("pane-thread-working-mark")) {
            for (index in 0..2) drawCircle(tint, radius = 1.dp.toPx(),
                center = androidx.compose.ui.geometry.Offset(size.width * (index + 1) / 4, size.height / 2))
        }
    }
}

@Composable
internal fun PaneThreadMenuItems(threads: List<com.bambouville.tessera.agent.platform.AgentPaneThread>,
    paneLabels: Map<Int, String> = emptyMap(), onOpen: (Int?) -> Unit) {
    val tokens = LocalTesseraTokens.current
    if (threads.size > 1) androidx.compose.material3.Text(
        stringResource(R.string.pane_thread_open), color = tokens.fgMuted,
    )
    threads.forEach { thread ->
        androidx.compose.material3.DropdownMenuItem(
            text = { androidx.compose.foundation.layout.Column {
                androidx.compose.material3.Text(if (threads.size == 1) stringResource(R.string.pane_thread_open) else paneLabels[thread.paneId]?.takeIf { it.isNotBlank() } ?: thread.provider,
                    color = tokens.fg)
                if (threads.size > 1) androidx.compose.material3.Text(thread.title, color = tokens.fgMuted)
            } },
            leadingIcon = { Icon(TesseraIcons.Agents, null, tint = tokens.fgMuted, modifier = Modifier.size(16.dp)) },
            onClick = { onOpen(thread.paneId) },
        )
    }
}
