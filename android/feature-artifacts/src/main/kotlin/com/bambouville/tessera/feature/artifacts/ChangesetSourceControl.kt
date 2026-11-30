package com.bambouville.tessera.feature.artifacts

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.bambouville.tessera.core.bridge.ChangesetBytes
import com.bambouville.tessera.design.*

internal data class ChangesetSourceComparison(val ref: String, val swapped: Boolean, val commits: Long?)

internal data class ChangesetSourceLabel(val title: String, val detail: String) {
    val description get() = "$title — $detail"
}

internal fun changesetSourceLabel(
    treePath: String, isMainCheckout: Boolean, branch: String?, comparison: ChangesetSourceComparison?,
    mainCheckout: String, uncommittedChanges: String, unknownCommits: String, commitLabel: (Long) -> String,
): ChangesetSourceLabel {
    if (comparison == null) {
        return ChangesetSourceLabel(changesetSourceTree(treePath, isMainCheckout, branch, mainCheckout), uncommittedChanges)
    }
    val current = changesetSourceBranch(branch)
    val chosen = changesetSourceBranch(comparison.ref)
    val base = if (comparison.swapped) current else chosen
    val tip = if (comparison.swapped) chosen else current
    return ChangesetSourceLabel("$base ← $tip", comparison.commits?.let(commitLabel) ?: unknownCommits)
}

private fun changesetSourceBranch(ref: String?): String =
    ref.orEmpty().removePrefix("refs/heads/").removePrefix("refs/remotes/").ifEmpty { "HEAD" }

private fun changesetSourceTree(path: String, isMainCheckout: Boolean, branch: String?, mainCheckout: String): String {
    val tree = if (isMainCheckout) mainCheckout else path.trimEnd('/').substringAfterLast('/').ifEmpty { path }
    return "$tree · ${changesetSourceBranch(branch)}"
}

@Composable
internal fun ChangesetSourceControl(
    state: ChangesetReviewState, root: ChangesetBytes, modifier: Modifier, compact: Boolean,
    onExpand: () -> Unit, onCompare: (String?, Boolean) -> Unit, onBranches: () -> Unit,
    onTree: ((ChangesetBytes) -> Unit)?, onAllTrees: () -> Unit,
) {
    val tokens = LocalTesseraTokens.current
    val locked = LocalArtifactsLocked.current
    val resources = LocalResources.current
    var expanded by remember { mutableStateOf(false) }
    LaunchedEffect(locked) { if (locked) expanded = false }
    val trees = state.sourceWorktrees
    val repository = state.probe?.repository
    val mainPath = trees.firstOrNull()?.path ?: repository?.takeIf { it.gitDirectory == it.commonDirectory }?.worktree
    val branch = repository?.branch ?: state.lastBranch ?: "…"
    val compare = state.compareRef?.let { ChangesetSourceComparison(it, state.compareSwapped, state.probe?.comparison?.commits) }
    val mainCheckout = stringResource(R.string.changeset_main_checkout)
    val label = changesetSourceLabel(root.text, root == mainPath, branch, compare, mainCheckout,
        stringResource(R.string.changeset_source_uncommitted), stringResource(R.string.changeset_source_unknown_commits)) { count ->
        resources.getQuantityString(R.plurals.changeset_source_commits, count.coerceIn(0, Int.MAX_VALUE.toLong()).toInt(), count)
    }
    val description = stringResource(R.string.changeset_source_showing, label.description)
    val commitsOnly = if (compare != null) stringResource(R.string.changeset_commits_only) else null
    val labelStyle = TesseraType.rowMicro.copy(fontSize = 12.sp)
    Box(modifier.then(if (compare != null) Modifier.testTag("changeset-comparison") else Modifier)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("changeset-source")
            .clickable(enabled = !locked, role = Role.Button) { expanded = true; onExpand() }
            .semantics { contentDescription = description; if (commitsOnly != null) stateDescription = commitsOnly }
            .padding(horizontal = 6.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            if (compare == null) Text("⎇", color = tokens.fgMuted, style = TesseraType.rowMicro,
                modifier = Modifier.clearAndSetSemantics {})
            Row(Modifier.weight(1f, fill = compact).clearAndSetSemantics {}, horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically) {
                // The source reads first: what this diff is, then its scope.
                Text(label.title, Modifier.weight(1f, fill = false), color = tokens.fg,
                    style = labelStyle.copy(fontWeight = FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                Text("— ${label.detail}", color = tokens.fgMuted, style = labelStyle, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Icon(TesseraIcons.ChevronDown, null, Modifier.size(12.dp), tint = tokens.fgMuted)
        }
        DropdownMenu(expanded && !locked, { expanded = false }, containerColor = tokens.panelBg) {
            ChangesetMenuHeading(R.string.changeset_source_show)
            ChangesetSourceMenuItem(stringResource(R.string.changeset_working_copy), chosen = compare == null,
                modifier = Modifier.testTag("changeset-working-copy")) {
                expanded = false
                if (compare != null) onCompare(null, false)
            }
            if (state.canChooseComparison) {
                state.defaultBranch?.takeIf { it.isNotBlank() }?.let { ref ->
                    DropdownMenuItem(text = { Text(stringResource(R.string.changeset_compare_default, changesetSourceBranch(ref))) },
                        modifier = Modifier.testTag("changeset-compare-default"), onClick = { expanded = false; onCompare(ref, false) })
                }
                DropdownMenuItem(text = { Text(stringResource(R.string.changeset_compare)) },
                    modifier = Modifier.testTag("changeset-source-compare"), onClick = { expanded = false; onBranches() })
                if (compare != null) DropdownMenuItem(text = { Text(stringResource(R.string.changeset_swap)) },
                    modifier = Modifier.testTag("changeset-swap"), onClick = { expanded = false; onCompare(compare.ref, !compare.swapped) })
            }
            HorizontalDivider(color = tokens.border)
            ChangesetMenuHeading(R.string.changeset_source_working_tree)
            for (tree in trees) {
                if (tree.bare || tree.prunable != null) continue
                val current = tree.path == root
                ChangesetSourceMenuItem(changesetSourceTree(tree.path.text, tree.path == mainPath, if (current) branch else tree.branch, mainCheckout),
                    chosen = current, enabled = current || onTree != null) {
                    expanded = false
                    if (!current) onTree?.invoke(tree.path)
                }
            }
            DropdownMenuItem(text = { Text(stringResource(R.string.changeset_all_worktrees)) },
                onClick = { expanded = false; onAllTrees() })
        }
    }
}

@Composable
private fun ChangesetSourceMenuItem(
    title: String, chosen: Boolean, modifier: Modifier = Modifier, enabled: Boolean = true, onClick: () -> Unit,
) {
    DropdownMenuItem(text = { Text(title, maxLines = 1, overflow = TextOverflow.MiddleEllipsis) }, onClick = onClick,
        enabled = enabled, modifier = modifier.semantics { selected = chosen },
        leadingIcon = { Box(Modifier.size(24.dp)) { if (chosen) Icon(TesseraIcons.Check, null) } })
}
