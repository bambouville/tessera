package com.bambouville.tessera.design

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.ui.platform.LocalContext
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ProvidableCompositionLocal
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily

/** Semantic aliases for the active Material You palette. */
@Immutable
data class TesseraTokens(
    val bg: Color,
    val panelBg: Color,
    val inputBg: Color,
    val inputBgSoft: Color,
    val fg: Color,
    val fgMuted: Color,
    val fgDim: Color,
    val fgFaint: Color,
    val accent: Color,
    val accentSoft: Color,
    val green: Color,
    val red: Color,
    val amber: Color,
    val border: Color,
    val borderStrong: Color,
    val isLight: Boolean,
)

private val DarkTokens = TesseraTokens(
    bg = Color(0xFF000000),
    panelBg = Color(0xFF0A0A0A),
    inputBg = Color(0xFF141414),
    inputBgSoft = Color(0xFF1C1C1E),
    fg = Color(0xFFFFFFFF),
    fgMuted = Color(0x99EBEBF5),
    fgDim = Color(0x59EBEBF5),
    fgFaint = Color(0x2EEBEBF5),
    accent = Color(0xFF5B9FFF),
    accentSoft = Color(0x245B9FFF),
    green = Color(0xFF30D158),
    red = Color(0xFFFF453A),
    amber = Color(0xFFFF9F0A),
    border = Color(0x14FFFFFF),
    borderStrong = Color(0x24FFFFFF),
    isLight = false,
)

private val LightTokens = TesseraTokens(
    bg = Color(0xFFF8F8FA),
    panelBg = Color(0xFFFFFFFF),
    inputBg = Color(0xFFFFFFFF),
    inputBgSoft = Color(0xFFF1F1F3),
    fg = Color(0xFF1A1A1A),
    fgMuted = Color(0x99000000),
    fgDim = Color(0x66000000),
    fgFaint = Color(0x2E000000),
    accent = Color(0xFF0060DF),
    accentSoft = Color(0x1A0060DF),
    green = Color(0xFF00A63C),
    red = Color(0xFFD70015),
    amber = Color(0xFFB26B00),
    border = Color(0x14000000),
    borderStrong = Color(0x24000000),
    isLight = true,
)

val LocalTesseraTokens: ProvidableCompositionLocal<TesseraTokens> =
    staticCompositionLocalOf { DarkTokens }

private val TesseraMono = FontFamily(Font(R.font.jetbrains_mono))

// Use the platform face with Material 3's unmodified sizes, weights and tracking.
private val MaterialType = Typography()
private val TesseraTypography = Typography(
    displayLarge = MaterialType.displayLarge.copy(fontFamily = FontFamily.Default),
    displayMedium = MaterialType.displayMedium.copy(fontFamily = FontFamily.Default),
    displaySmall = MaterialType.displaySmall.copy(fontFamily = FontFamily.Default),
    headlineLarge = MaterialType.headlineLarge.copy(fontFamily = FontFamily.Default),
    headlineMedium = MaterialType.headlineMedium.copy(fontFamily = FontFamily.Default),
    headlineSmall = MaterialType.headlineSmall.copy(fontFamily = FontFamily.Default),
    titleLarge = MaterialType.titleLarge.copy(fontFamily = FontFamily.Default),
    titleMedium = MaterialType.titleMedium.copy(fontFamily = FontFamily.Default),
    titleSmall = MaterialType.titleSmall.copy(fontFamily = FontFamily.Default),
    bodyLarge = MaterialType.bodyLarge.copy(fontFamily = FontFamily.Default),
    bodyMedium = MaterialType.bodyMedium.copy(fontFamily = FontFamily.Default),
    bodySmall = MaterialType.bodySmall.copy(fontFamily = FontFamily.Default),
    labelLarge = MaterialType.labelLarge.copy(fontFamily = FontFamily.Default),
    labelMedium = MaterialType.labelMedium.copy(fontFamily = FontFamily.Default),
    labelSmall = MaterialType.labelSmall.copy(fontFamily = FontFamily.Default),
)

/** Semantic aliases keep existing screens on the Material 3 type scale. */
object TesseraType {
    val hero = TesseraTypography.headlineLarge
    val page = TesseraTypography.headlineMedium
    val sheet = TesseraTypography.headlineSmall
    val section = TesseraTypography.titleSmall
    val rowTitle = TesseraTypography.titleMedium
    val rowMeta = TesseraTypography.bodyMedium
    val rowMicro = TesseraTypography.bodySmall
    val kicker = TesseraTypography.titleSmall
    val button = TesseraTypography.labelLarge
    val fieldLabel = TesseraTypography.bodySmall
    val body = TesseraTypography.bodyLarge
    val bodySmall = TesseraTypography.bodyMedium
    val navLabel = TesseraTypography.labelMedium
    // Only verbatim machine text uses JetBrains Mono. Terminal preferences live separately.
    val code = TesseraTypography.bodySmall.copy(fontFamily = TesseraMono)
}

@Composable
fun TesseraTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val scheme = if (darkTheme) dynamicDarkColorScheme(LocalContext.current)
        else dynamicLightColorScheme(LocalContext.current)
    val base = if (darkTheme) DarkTokens else LightTokens
    val tokens = base.copy(
        bg = scheme.background, panelBg = scheme.surface, inputBg = scheme.surfaceContainer,
        inputBgSoft = scheme.surfaceContainerHigh, fg = scheme.onSurface,
        fgMuted = scheme.onSurfaceVariant, fgDim = scheme.onSurfaceVariant,
        fgFaint = scheme.onSurface.copy(alpha = 0.38f), accent = scheme.primary,
        accentSoft = scheme.primaryContainer, red = scheme.error,
        border = scheme.outlineVariant, borderStrong = scheme.outline,
    )
    CompositionLocalProvider(LocalTesseraTokens provides tokens) {
        MaterialTheme(colorScheme = scheme, typography = TesseraTypography, content = content)
    }
}
