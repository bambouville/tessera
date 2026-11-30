package com.bambouville.tessera.files

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.design.*
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.collectLatest

/** The repository holding [directory], looked up again whenever the route or
 * foreground state changes (passive: never opens a connection). What is shown
 * stays until a new attempt answers, keeping a known count over the brief
 * not-yet-counted state: a foreground return must not flicker the entry. */
@Composable
fun rememberChangesetLocation(host: String?, directory: String?): ChangesetLocation? {
    val access = LocalChangesetAccess.current
    val location by produceState<ChangesetLocation?>(null, access, host, directory) {
        value = null
        if (access != null && host != null && directory != null) {
            access.availability(host).collectLatest { opportunity ->
                var answered: ChangesetLocation? = null
                // Also attempt unavailable opportunities so route/gating failures are observable.
                access.locateUpdates(host, directory).collect { found ->
                    answered = found
                    if (found != null) value = found.keepingKnownCount(value)
                }
                // Only an attempt that could reach the host takes the entry away.
                if (opportunity != null && answered == null) value = null
            }
        }
    }
    return location
}

/** Probe only while this entry point is composed; capability never opens a connection. */
@Composable
fun ChangesetFolderEntry(host: String?, directory: String?, menu: Boolean = false, onOpened: () -> Unit = {}) {
    val access = LocalChangesetAccess.current
    val found = rememberChangesetLocation(host, directory) ?: return
    val open = { if (host != null) access?.open(host, found.directoryToken); onOpened() }
    if (menu) DropdownMenuItem(text = { Text(stringResource(R.string.files_changes_here)) }, onClick = open, modifier = Modifier.testTag("changeset-window-entry"))
    else Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(onClick = open).padding(12.dp).testTag("changeset-files-entry")) {
        Text("± " + if (found.count >= 0) pluralStringResource(R.plurals.files_changes_count, found.count, found.count) else stringResource(R.string.files_changes_here), Modifier.weight(1f), color = LocalTesseraTokens.current.fg)
        Text("${found.branch} ›", color = LocalTesseraTokens.current.fgMuted, style = TesseraType.rowMicro)
    }
}
