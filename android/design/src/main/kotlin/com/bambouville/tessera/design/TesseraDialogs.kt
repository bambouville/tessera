package com.bambouville.tessera.design

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties

/** Buttons in alert action slots inherit Material's text-button treatment. */
internal val LocalTesseraDialogActions = androidx.compose.runtime.staticCompositionLocalOf { false }

/** Alerts use stock Material layout; content-only pickers use a modal sheet. */
@OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
fun TesseraDialog(
    title: String,
    onDismissRequest: () -> Unit,
    modifier: Modifier = Modifier,
    dismissOnClickOutside: Boolean = true,
    actions: (@Composable RowScope.() -> Unit)? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    if (actions == null) {
        androidx.compose.material3.ModalBottomSheet(onDismissRequest = onDismissRequest, modifier = modifier) {
            Text(title, style = androidx.compose.material3.MaterialTheme.typography.headlineSmall,
                modifier = Modifier.padding(horizontal = 24.dp, vertical = 8.dp))
            Column(Modifier.fillMaxWidth().weight(1f, fill = false)
                .verticalScroll(rememberScrollState()).padding(24.dp).imePadding(),
                verticalArrangement = Arrangement.spacedBy(12.dp), content = content)
        }
    } else {
        androidx.compose.material3.AlertDialog(
            onDismissRequest = onDismissRequest,
            modifier = modifier.imePadding(),
            properties = DialogProperties(dismissOnClickOutside = dismissOnClickOutside),
            title = { Text(title) },
            text = {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(12.dp), content = content)
            },
            confirmButton = {
                androidx.compose.runtime.CompositionLocalProvider(LocalTesseraDialogActions provides true) {
                    androidx.compose.foundation.layout.FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End,
                        content = actions)
                }
            },
        )
    }
}

/**
 * Full-screen form.
 *
 * A phone-width host or key editor is a form, not an alert: six fields plus pickers
 * do not fit a centred dialog once the IME is up, and anchored menus inside one land
 * on its own buttons. Material's guidance for exactly this case is a full-screen
 * dialog, with cancel and confirm living in a fixed header the content scrolls
 * under.
 */
@OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
@Composable
fun TesseraFormDialog(
    title: String,
    onCancel: () -> Unit,
    cancelLabel: String,
    submitLabel: String,
    onSubmit: () -> Unit,
    modifier: Modifier = Modifier,
    submitEnabled: Boolean = true,
    content: @Composable ColumnScope.() -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    Dialog(
        onDismissRequest = onCancel,
        // The form owns the whole screen, so it paints edge to edge and applies the
        // system-bar insets itself. Letting the dialog window inset instead leaves
        // grey scrim bands above and below a page that is meant to read as full-screen.
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        Surface(modifier = modifier.fillMaxSize(), color = tokens.bg) {
            Column(
                Modifier
                    .fillMaxSize()
                    .statusBarsPadding()
                    .navigationBarsPadding()
                    .imePadding(),
            ) {
                androidx.compose.material3.TopAppBar(
                    title = { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    navigationIcon = {
                        TesseraIconButton(icon = TesseraIcons.Close, contentDescription = cancelLabel, onClick = onCancel)
                    },
                    actions = {
                        androidx.compose.material3.TextButton(onClick = onSubmit, enabled = submitEnabled,
                            modifier = Modifier.heightIn(min = 48.dp)) { Text(submitLabel) }
                    },
                    windowInsets = androidx.compose.foundation.layout.WindowInsets(0, 0, 0, 0),
                )
                Column(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .verticalScroll(rememberScrollState())
                        .padding(horizontal = 18.dp, vertical = 18.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                    content = content,
                )
            }
        }
    }
}

/** Destructive or plain confirmation with a single sentence of consequence. */
@Composable
fun TesseraConfirmDialog(
    title: String,
    body: String,
    confirmLabel: String,
    cancelLabel: String,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
    destructive: Boolean = false,
    confirmEnabled: Boolean = true,
) {
    androidx.compose.material3.AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { Text(body, Modifier.verticalScroll(rememberScrollState())) },
        dismissButton = {
            androidx.compose.material3.TextButton(onClick = onDismiss, modifier = Modifier.heightIn(min = 48.dp)) {
                Text(cancelLabel)
            }
        },
        confirmButton = {
            androidx.compose.material3.TextButton(onClick = onConfirm, enabled = confirmEnabled,
                modifier = Modifier.heightIn(min = 48.dp),
                colors = androidx.compose.material3.ButtonDefaults.textButtonColors(contentColor =
                    if (destructive) androidx.compose.material3.MaterialTheme.colorScheme.error
                    else androidx.compose.material3.MaterialTheme.colorScheme.primary)) { Text(confirmLabel) }
        },
    )
}

/**
 * Single-choice picker presented as its own surface.
 *
 * Replaces the anchored `DropdownMenu`s that could overlap a dialog's action row:
 * a full list with 52dp rows is also far easier to hit on a phone than a popup
 * sized to its longest label.
 */
@Composable
fun TesseraOptionPicker(
    title: String,
    options: List<String>,
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    onDismiss: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    TesseraDialog(title = title, onDismissRequest = onDismiss) {
        Column(Modifier.fillMaxWidth()) {
            options.forEachIndexed { index, option ->
                val selected = index == selectedIndex
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 52.dp)
                        .clickable(role = Role.RadioButton) { onSelect(index) }
                        .padding(vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Text(
                        option,
                        modifier = Modifier.weight(1f),
                        style = TesseraType.rowTitle,
                        color = if (selected) tokens.accent else tokens.fg,
                    )
                    if (selected) {
                        Icon(
                            TesseraIcons.Check,
                            contentDescription = null,
                            tint = tokens.accent,
                            modifier = Modifier.size(18.dp),
                        )
                    } else {
                        Box(Modifier.size(18.dp))
                    }
                }
                if (index != options.lastIndex) TesseraHairline()
            }
        }
    }
}

/**
 * Vertical action stack for a detail sheet whose actions are peers rather than a
 * confirm/cancel pair — Copy, Share, and Install all do different things and none
 * of them is the dialog's "OK".
 */
@Composable
fun TesseraActionStack(
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(8.dp),
        content = content,
    )
}
