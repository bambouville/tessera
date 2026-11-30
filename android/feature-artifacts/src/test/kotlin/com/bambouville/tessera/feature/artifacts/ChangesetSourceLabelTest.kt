package com.bambouville.tessera.feature.artifacts

import org.junit.Assert.assertEquals
import org.junit.Test

class ChangesetSourceLabelTest {
    private fun label(path: String, main: Boolean, branch: String?, comparison: ChangesetSourceComparison? = null): String =
        changesetSourceLabel(path, main, branch, comparison, "Main checkout", "Uncommitted changes", "… commits") { count ->
            if (count == 1L) "1 commit" else "$count commits"
        }.description

    @Test fun uncommittedSourceNamesTheCheckoutAndBranch() {
        assertEquals("Main checkout · main — Uncommitted changes", label("/repo", true, "main"))
        assertEquals("image-enter · feature/image-enter — Uncommitted changes",
            label("/worktrees/image-enter/", false, "refs/heads/feature/image-enter"))
        assertEquals("image-enter · HEAD — Uncommitted changes", label("/worktrees/image-enter", false, null))
    }

    @Test fun comparisonSourceNamesBaseAndTipInBothDirections() {
        val ref = "refs/remotes/origin/main"
        assertEquals("origin/main ← feature — 3 commits",
            label("/repo", true, "feature", ChangesetSourceComparison(ref, false, 3)))
        assertEquals("feature ← origin/main — 1 commit",
            label("/repo", true, "feature", ChangesetSourceComparison(ref, true, 1)))
        assertEquals("origin/main ← feature — … commits",
            label("/repo", true, "feature", ChangesetSourceComparison(ref, false, null)))
    }
}
