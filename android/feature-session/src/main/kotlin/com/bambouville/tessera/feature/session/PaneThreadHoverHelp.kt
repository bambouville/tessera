package com.bambouville.tessera.feature.session

import android.view.WindowManager
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.*
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraType
import kotlinx.coroutines.delay

internal fun paneThreadTooltipText(provider: String, stateWords: String?, counts: String,
    shortcutHint: String?, focused: Boolean): String? = stateWords?.let {
    listOfNotNull("$provider · $it", counts.takeIf(String::isNotEmpty), shortcutHint?.takeIf { focused && it.isNotEmpty() }).joinToString("\n")
}

@Composable
internal fun paneThreadHoverText(provider: String, state: String?, counts: String = "", focused: Boolean): String? =
    paneThreadTooltipText(provider, state?.let { paneThreadStateWords(it) }, counts,
        stringResource(R.string.pane_thread_shortcut_hint, "Meta+Shift+A"), focused)

/** An unconsumed hover observer. Touch still reaches the original control. */
@Composable
internal fun PaneThreadHoverHelp(text: String?, content: @Composable () -> Unit) {
    val tokens = LocalTesseraTokens.current
    var hovering by remember(text) { mutableStateOf(false) }
    var shown by remember(text) { mutableStateOf(false) }
    LaunchedEffect(hovering, text) {
        shown = false
        if (hovering && text != null) { delay(400); shown = true }
    }
    Box(Modifier.pointerInput(text) {
        awaitPointerEventScope {
            while (true) {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                when (event.type) {
                    PointerEventType.Enter -> hovering = true
                    PointerEventType.Exit, PointerEventType.Press, PointerEventType.Scroll -> { hovering = false; shown = false }
                }
            }
        }
    }) {
        content()
        if (shown && text != null) Popup(
            popupPositionProvider = object : PopupPositionProvider {
                override fun calculatePosition(anchorBounds: IntRect, windowSize: IntSize,
                    layoutDirection: LayoutDirection, popupContentSize: IntSize): IntOffset = IntOffset(
                    anchorBounds.left.coerceIn(0, (windowSize.width - popupContentSize.width).coerceAtLeast(0)),
                    anchorBounds.bottom.coerceAtMost((windowSize.height - popupContentSize.height).coerceAtLeast(0)))
            },
            properties = PopupProperties(
                flags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
                dismissOnBackPress = false, dismissOnClickOutside = false),
        ) {
            Text(text, style = TesseraType.rowMeta, color = tokens.fg,
                modifier = Modifier.widthIn(max = 340.dp).background(tokens.panelBg, RoundedCornerShape(8.dp))
                    .border(0.5.dp, tokens.border, RoundedCornerShape(8.dp)).padding(10.dp)
                    .testTag("pane-thread-hover-help"))
        }
    }
}
