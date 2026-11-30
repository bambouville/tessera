package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.ChangesetBytes
import com.bambouville.tessera.core.bridge.ChangesetFileSummary
import com.bambouville.tessera.core.bridge.ChangesetTarget
import org.junit.Assert.*
import org.junit.Test

class ChangesetFileTreeTest {
    private fun file(path: String) = ChangesetFileSummary(path, ChangesetBytes(path), null, "modified", null, 1, 1, false)

    @Test fun onlyDirectoriesWithoutFilesCompact() {
        val tree = changesetFileTree(listOf(file("android/app/src/main/AndroidManifest.xml"), file("android/app/src/main/kotlin/App.kt")))
        assertEquals(listOf("android/app/src/main", "kotlin", "App.kt", "AndroidManifest.xml"), tree.rows.map { it.name })
        assertEquals(listOf(0, 1, 2, 1), tree.rows.map { it.depth })
    }

    @Test fun directoriesPrecedeFilesAndEachGroupSortsIgnoringCase() {
        val tree = changesetFileTree(listOf(
            file("aardvark"), file("zDir/z.kt"), file("apple/Src/zebra.kt"),
            file("apple/Src/Beta.kt"), file("Banana.md"), file("apple/Src/case.kt"), file("apple/Src/Case.kt"),
        ))
        assertEquals(listOf("apple/Src", "Beta.kt", "Case.kt", "case.kt", "zebra.kt", "zDir", "z.kt", "aardvark", "Banana.md"),
            tree.rows.map { it.name })
    }

    @Test fun steppingCrossesCollapsedDirectoriesAndRevealsDestinationAncestors() {
        val first = file("a/one.kt")
        val second = file("b/src/two.kt")
        val third = file("README.md")
        val tree = changesetFileTree(listOf(third, second, first))
        val twoAncestors = tree.ancestors(second.path).toSet()
        assertFalse(tree.visibleRows(twoAncestors).any { it.key == second.id })
        assertEquals(second.path, tree.step(first.path, true))
        assertEquals(first.path, tree.step(second.path, false))
        assertEquals(third.path, tree.step(second.path, true))
        assertEquals(third.path, tree.step(first.path, false))
        assertEquals(first.path, tree.step(third.path, true))
        val collapsed = twoAncestors + tree.ancestors(first.path)
        assertEquals(listOf("a", "b/src", "two.kt", "README.md"),
            tree.visibleRows(collapsed - twoAncestors).map { it.name })
    }

    @Test fun appendedPagesCanSplitACompactedChainWithoutChangingTheFolderKey() {
        val first = file("src/main/kotlin/App.kt")
        val second = file("src/main/assets/icon.png")
        val before = changesetFileTree(listOf(first))
        val after = changesetFileTree(listOf(first, second))
        assertEquals("folder:c3Jj", before.rows.first().key)
        assertEquals(listOf("folder:c3Jj", "folder:c3JjL21haW4vYXNzZXRz", "folder:c3JjL21haW4va290bGlu"),
            after.rows.filterIsInstance<ChangesetTreeRow.Folder>().map { it.key })
        val collapsed = setOf(before.rows.first().key)
        assertEquals(listOf("src/main/kotlin"), before.visibleRows(collapsed).map { it.name })
        assertEquals(listOf("src/main"), after.visibleRows(collapsed).map { it.name })
        assertEquals(listOf("src/main", "assets", "icon.png", "kotlin", "App.kt"), after.rows.map { it.name })
        assertEquals(first.path, after.step(second.path, true))
        assertEquals(before.rows.last().key, after.rows.last().key)
    }

    @Test fun manyDeepUniqueChainsOnlyEmitOneFolderKeyEach() {
        val chain = "d/".repeat(900)
        val files = (100..179).map { file("dir$it/${chain}App.kt") }
        val tree = changesetFileTree(files)
        val folders = tree.rows.filterIsInstance<ChangesetTreeRow.Folder>()
        assertEquals(files.size, folders.size)
        assertEquals(files.size * 2, tree.rows.size)
        assertEquals("folder:ZGlyMTAw", folders.first().key)
        assertEquals("dir100/" + chain.dropLast(1), folders.first().name)
    }

    @Test fun changeStepsFollowTreeOrderWithoutWrappingAndKeepTheOrderWithinEachFile() {
        val a = file("A.kt")
        val b = file("z/B.kt")
        val tree = changesetFileTree(listOf(a, b))
        val aFirst = ChangesetTarget(a.id, fileIndex = 0, changeIndex = 0)
        val aLast = aFirst.copy(changeIndex = 1)
        val bFirst = ChangesetTarget(b.id, fileIndex = 1, changeIndex = 0)
        val bLast = bFirst.copy(changeIndex = 1)
        val targets = listOf(aFirst, aLast, bFirst, bLast)
        assertEquals(b.path, tree.step(a.path, true))
        assertEquals(bFirst, tree.stepChange(targets, null, b.path, true))
        assertEquals(bLast, tree.stepChange(targets, bFirst, b.path, true))
        assertEquals(aFirst, tree.stepChange(targets, bLast, b.path, true))
        assertEquals(bLast, tree.stepChange(targets, aFirst, a.path, false))
        assertEquals(aFirst, tree.stepChange(targets, aLast, a.path, false))
        assertNull(tree.stepChange(targets, aLast, a.path, true))
        assertNull(tree.stepChange(targets, bFirst, b.path, false))
        // Nothing open yet: keys start at the tree's first file, or its last going back.
        assertEquals(b.path, tree.step(null, true))
        assertEquals(a.path, tree.step(null, false))
        assertEquals(bFirst, tree.stepChange(targets, null, null, true))
        assertEquals(aLast, tree.stepChange(targets, null, null, false))
    }

    @Test fun nonUtf8FolderNamesKeepDifferentByteIdentities() {
        val first = file("a.txt").copy(path = ChangesetBytes(byteArrayOf(0x80.toByte(), '/'.code.toByte(), 'a'.code.toByte())))
        val second = file("b.txt").copy(path = ChangesetBytes(byteArrayOf(0x81.toByte(), '/'.code.toByte(), 'b'.code.toByte())))
        val tree = changesetFileTree(listOf(first, second))
        assertEquals(2, tree.rows.filterIsInstance<ChangesetTreeRow.Folder>().map { it.key }.distinct().size)
        assertNotEquals(tree.ancestors(first.path), tree.ancestors(second.path))
    }
}
