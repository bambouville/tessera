package com.bambouville.tessera.feature.artifacts

import kotlin.math.roundToInt

/** WebView.scrollX/Y and scrollTo use native pixels; JavaScript uses CSS pixels.
 * WebView.scale includes density and page zoom. Convert only at that boundary. */
internal object ArtifactWebNativePixels {
    fun fromCss(css: Double, scale: Float): Int = (css * scale).roundToInt()
    fun toCss(nativePx: Int, scale: Float): Double = if (scale > 0f) nativePx / scale.toDouble() else Double.NaN
    fun maximum(contentHeightCss: Int, scale: Float, viewportNativePx: Int): Double =
        (contentHeightCss * scale.toDouble() - viewportNativePx).coerceAtLeast(0.0)
}
