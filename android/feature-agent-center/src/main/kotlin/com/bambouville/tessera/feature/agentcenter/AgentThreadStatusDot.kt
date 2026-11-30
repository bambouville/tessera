package com.bambouville.tessera.feature.agentcenter

import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.keyframes
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.MotionDurationScale
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.tesseraSystemAnimationsRemoved

internal enum class AgentDotMotion { Steady, Breathing, Glow }

/** Attention changes tone, never whether a working dot moves. */
internal fun agentDotMotion(status: String, reducedMotion: Boolean = false): AgentDotMotion = when {
    status != "working" -> AgentDotMotion.Steady
    reducedMotion -> AgentDotMotion.Glow
    else -> AgentDotMotion.Breathing
}

// Each leg has its own default tween easing, as in PaneThreadGlyph.
// Reverse mode would reverse the easing on the return leg, unlike the glyph.
internal val AgentDotBreathingSpec = infiniteRepeatable<Float>(keyframes {
    durationMillis = 2300
    1f at 0 using FastOutSlowInEasing
    0.35f at 1150 using FastOutSlowInEasing
    1f at 2300
})

@Composable
internal fun rememberAgentDotReducedMotion(): Boolean {
    val context = LocalContext.current
    val composeScale = rememberCoroutineScope().coroutineContext[MotionDurationScale]?.scaleFactor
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
    return removed || composeScale == 0f
}

@Composable
internal fun agentDotColor(status: String, attention: String): Color {
    val tokens = LocalTesseraTokens.current
    return when (agentStatusDotTone(status, attention)) {
        AgentStatusDotTone.Amber -> tokens.amber
        AgentStatusDotTone.Green -> tokens.green
        AgentStatusDotTone.Faint -> tokens.fgFaint
    }
}

/** Shared by rows, candidates, title badges and legend samples. Always 7dp. */
@Composable
internal fun AgentThreadStatusDot(
    color: Color, status: String, modifier: Modifier = Modifier,
    reducedMotion: Boolean = rememberAgentDotReducedMotion(),
) {
    val motion = agentDotMotion(status, reducedMotion)
    val opacity = if (motion == AgentDotMotion.Breathing) {
        // InfiniteAnimationPolicy lets Compose tests idle; no endless effect loop.
        rememberInfiniteTransition(label = "thread-working").animateFloat(
            initialValue = 1f, targetValue = 0.35f,
            animationSpec = AgentDotBreathingSpec,
            label = "thread-working-alpha",
        )
    } else null
    val halo = if (motion == AgentDotMotion.Glow) Modifier.drawBehind {
        val dotRadius = size.minDimension / 2f
        val haloRadius = dotRadius + 4.dp.toPx()
        drawCircle(Brush.radialGradient(
            0f to color.copy(alpha = 0.6f),
            dotRadius / haloRadius to color.copy(alpha = 0.3f),
            1f to Color.Transparent, center = center, radius = haloRadius,
        ), radius = haloRadius)
    } else Modifier
    Box(modifier.size(7.dp).then(halo).graphicsLayer {
        // Read only in the layer: no row recomposition on animation frames.
        alpha = opacity?.value ?: 1f
    }.background(color, CircleShape))
}

@Composable
internal fun AgentStatusDot(row: AgentThreadRow, reducedMotion: Boolean = rememberAgentDotReducedMotion()) {
    AgentThreadStatusDot(agentDotColor(row.status, row.attention), row.status,
        Modifier.testTag("agent-status-dot-${row.key}"), reducedMotion)
}
