package com.bambouville.tessera.feature.agentcenter

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.core.bridge.SharedPaneThreadChip
import com.bambouville.tessera.design.*

internal object AgentStatusLegend {
    enum class Section(val title: Int) {
        Dots(R.string.agent_status_dots), Pane(R.string.agent_status_pane), Counts(R.string.agent_status_counts)
    }
    data class Entry(val id: String, val section: Section, val words: Int, val tone: String,
        val input: SharedPaneThreadChip.Input, val breathes: Boolean = false, val countKind: String? = null)
    val entries = listOf(
        Entry("dot-working", Section.Dots, R.string.agent_status_working_blinks, "green", SharedPaneThreadChip.Input(status = "working"), breathes = true),
        Entry("dot-finished", Section.Dots, R.string.agent_status_finished, "green", SharedPaneThreadChip.Input(status = "finished")),
        Entry("dot-waiting", Section.Dots, R.string.agent_status_waiting, "amber", SharedPaneThreadChip.Input(status = "waitingForInput")),
        Entry("dot-idle", Section.Dots, R.string.agent_status_not_running, "faint", SharedPaneThreadChip.Input(status = "unavailable")),
        Entry("pane-working", Section.Pane, R.string.agent_status_working, "green", SharedPaneThreadChip.Input(status = "working")),
        Entry("pane-finished", Section.Pane, R.string.agent_status_finished, "green", SharedPaneThreadChip.Input(status = "finished")),
        Entry("pane-waiting", Section.Pane, R.string.agent_status_needs_you, "amber", SharedPaneThreadChip.Input(status = "waitingForInput")),
        Entry("pane-other", Section.Pane, R.string.agent_status_other_waiting, "amber", SharedPaneThreadChip.Input(status = "idle", agentWaiting = 1, waiting = 1)),
        Entry("pane-failed", Section.Pane, R.string.agent_status_failed, "red", SharedPaneThreadChip.Input(status = "unavailable", lifecycleEvents = listOf("StopFailure"))),
        Entry("pane-idle", Section.Pane, R.string.agent_status_idle, "neutral", SharedPaneThreadChip.Input(status = "idle")),
        Entry("count-waiting", Section.Counts, R.string.agent_status_n_waiting, "amber", SharedPaneThreadChip.Input(waiting = 1), countKind = "waiting"),
        Entry("count-failed", Section.Counts, R.string.agent_status_n_failed, "red", SharedPaneThreadChip.Input(failed = 1), countKind = "failed"),
        Entry("count-finished", Section.Counts, R.string.agent_status_n_finished, "green", SharedPaneThreadChip.Input(finished = 1), countKind = "finished"),
    )
}

/**
 * The Agents list's overflow. It holds the status legend, which iOS keeps in
 * its More menu too: a dropdown beside the bar on a tablet, a sheet on a phone.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentListMoreButton() {
    val tokens = LocalTesseraTokens.current
    var menu by remember { mutableStateOf(false) }
    var shown by remember { mutableStateOf(false) }
    val phone = with(LocalDensity.current) { LocalWindowInfo.current.containerSize.width.toDp() } < 600.dp
    Box {
        TesseraIconButton(TesseraIcons.MoreVertical, stringResource(R.string.agent_center_more), { menu = true },
            Modifier.testTag("agent-list-more"))
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            DropdownMenuItem(
                text = { Text(stringResource(R.string.agent_status_help)) },
                leadingIcon = { Icon(TesseraIcons.Help, contentDescription = null) },
                onClick = { menu = false; shown = true },
                modifier = Modifier.testTag("agent-status-help"),
            )
        }
        if (shown && !phone) DropdownMenu(expanded = true, onDismissRequest = { shown = false },
            modifier = Modifier.widthIn(max = 400.dp)) { AgentStatusLegendContent() }
    }
    if (shown && phone) ModalBottomSheet(onDismissRequest = { shown = false },
        containerColor = tokens.panelBg, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        AgentStatusLegendContent(Modifier.imePadding().navigationBarsPadding())
    }
}

@Composable
internal fun AgentStatusLegendContent(modifier: Modifier = Modifier) {
    val tokens = LocalTesseraTokens.current
    Column(modifier.heightIn(max = 640.dp).verticalScroll(rememberScrollState()).padding(20.dp)
        .testTag("agent-status-legend"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.agent_status_help), style = TesseraType.section, color = tokens.fg)
        AgentStatusLegend.Section.entries.forEach { section ->
            Text(stringResource(section.title), style = TesseraType.body, color = tokens.fg)
            AgentStatusLegend.entries.filter { it.section == section }.forEach { entry ->
                val color = when (entry.tone) {
                    "green" -> tokens.green; "amber" -> tokens.amber; "red" -> tokens.red
                    "faint" -> tokens.fgFaint; else -> tokens.fgMuted
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
                    modifier = Modifier.semantics(mergeDescendants = true) {}) {
                    Box(Modifier.size(24.dp), contentAlignment = Alignment.Center) {
                        if (section == AgentStatusLegend.Section.Dots) {
                            AgentThreadStatusDot(color, entry.input.status ?: "idle",
                                Modifier.testTag("agent-status-swatch-${entry.id}"))
                        } else Icon(entry.countKind?.let(TesseraIcons::agentCountMark) ?: TesseraIcons.Agents,
                            null, tint = color, modifier = Modifier.size(if (entry.countKind != null) 12.dp else 16.dp)
                                .testTag("agent-status-swatch-${entry.id}"))
                    }
                    Text(stringResource(entry.words), style = TesseraType.body, color = tokens.fg)
                }
            }
        }
        Text(stringResource(R.string.agent_status_blink_note), style = TesseraType.body, color = tokens.fgMuted)
        Text(stringResource(R.string.agent_status_motion_note), style = TesseraType.body, color = tokens.fgMuted)
        Text(stringResource(R.string.agent_status_compact_note), style = TesseraType.body, color = tokens.fgMuted)
    }
}
