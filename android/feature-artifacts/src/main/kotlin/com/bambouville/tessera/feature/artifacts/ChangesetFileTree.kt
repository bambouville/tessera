package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.ChangesetBytes
import com.bambouville.tessera.core.bridge.ChangesetFileSummary
import com.bambouville.tessera.core.bridge.ChangesetTarget
import java.util.Base64

internal sealed interface ChangesetTreeRow {
    val depth: Int
    val name: String
    val key: String

    data class Folder(override val key: String, override val name: String, override val depth: Int, val path: String) : ChangesetTreeRow
    data class File(val summary: ChangesetFileSummary, override val name: String, override val depth: Int) : ChangesetTreeRow {
        override val key get() = summary.id
    }
}

internal class ChangesetFileTree(val rows: List<ChangesetTreeRow>) {
    private val files = rows.filterIsInstance<ChangesetTreeRow.File>().map { it.summary }
    private val fileIndices = files.withIndex().associate { it.value.path to it.index }
    private val targetFileIndices = files.withIndex().associate { it.value.id to it.index }
    private val ancestors = buildMap {
        val parents = mutableListOf<String>()
        for (row in rows) {
            while (parents.size > row.depth) parents.removeAt(parents.lastIndex)
            when (row) {
                is ChangesetTreeRow.Folder -> parents += row.key
                is ChangesetTreeRow.File -> put(row.summary.path, parents.toList())
            }
        }
    }

    fun ancestors(path: ChangesetBytes?): List<String> = ancestors[path].orEmpty()

    fun step(path: ChangesetBytes?, forward: Boolean): ChangesetBytes? {
        // Nothing open yet: the first step opens the tree's first (or last) file.
        val index = fileIndices[path] ?: return (if (forward) files.firstOrNull() else files.lastOrNull())?.path
        val delta = if (forward) 1 else -1
        return files[(index + delta + files.size) % files.size].path
    }

    fun stepChange(targets: List<ChangesetTarget>, current: ChangesetTarget?,
        path: ChangesetBytes?, forward: Boolean): ChangesetTarget? {
        val index = current?.let(targets::indexOf) ?: -1
        val delta = if (forward) 1 else -1
        if (index >= 0) {
            val adjacent = targets.getOrNull(index + delta)
            if (adjacent?.fileID == current?.fileID) return adjacent
        }
        val start = if (path == null && files.isNotEmpty()) (if (forward) 0 else files.size - 1) else null
        val rank = (if (index >= 0) targetFileIndices[current?.fileID] else fileIndices[path] ?: start) ?: return null
        val minimumDistance = if (index >= 0) 1 else 0
        var nearestDistance = files.size
        var next: ChangesetTarget? = null
        // The index is grouped in flat file order. At a file boundary, select the nearest
        // file in tree order using its first or last target, without sorting the index.
        for (target in if (forward) targets else targets.asReversed()) {
            val destination = targetFileIndices[target.fileID] ?: continue
            val distance = (destination - rank) * delta
            if (distance in minimumDistance until nearestDistance) {
                next = target
                nearestDistance = distance
                if (distance == minimumDistance) break
            }
        }
        return next
    }

    fun visibleRows(collapsed: Set<String>): List<ChangesetTreeRow> {
        if (collapsed.isEmpty()) return rows
        return buildList {
            var hiddenBelow: Int? = null
            for (row in rows) {
                if (hiddenBelow?.let { row.depth > it } == true) continue
                hiddenBelow = null
                add(row)
                if (row is ChangesetTreeRow.Folder && row.key in collapsed) hiddenBelow = row.depth
            }
        }
    }
}

private class ChangesetDirectory(val sourcePath: ByteArray, val prefixEnd: Int, val name: String) {
    val folders = mutableMapOf<ChangesetBytes, ChangesetDirectory>()
    val files = mutableListOf<Pair<String, ChangesetFileSummary>>()
}

internal fun changesetFileTree(files: List<ChangesetFileSummary>): ChangesetFileTree {
    val root = ChangesetDirectory(byteArrayOf(), 0, "")
    val base64 = Base64.getUrlEncoder().withoutPadding()
    for (file in files) {
        val path = file.path.bytes
        var start = 0
        var folder = root
        for (end in path.indices) {
            if (path[end] != '/'.code.toByte()) continue
            val component = ChangesetBytes(path.copyOfRange(start, end))
            folder = folder.folders.getOrPut(component) {
                ChangesetDirectory(path, end, component.text)
            }
            start = end + 1
        }
        folder.files += path.copyOfRange(start, path.size).decodeToString() to file
    }

    val nameOrder = String.CASE_INSENSITIVE_ORDER.then(naturalOrder<String>())
    return ChangesetFileTree(buildList {
        fun visit(directory: ChangesetDirectory, depth: Int, parent: String) {
            // Only these siblings emit rows. Their byte keys also break display-name ties.
            val folders = directory.folders.values.map { folder ->
                folder to ("folder:" + base64.encodeToString(folder.sourcePath.copyOfRange(0, folder.prefixEnd)))
            }.sortedWith(compareBy<Pair<ChangesetDirectory, String>, String>(nameOrder) { it.first.name }.thenBy { it.second })
            for ((first, key) in folders) {
                var last = first
                val names = mutableListOf(first.name)
                while (last.folders.size == 1 && last.files.isEmpty()) {
                    last = last.folders.values.single()
                    names += last.name
                }
                val name = names.joinToString("/")
                val path = parent + name
                add(ChangesetTreeRow.Folder(key, name, depth, path))
                visit(last, depth + 1, "$path/")
            }
            directory.files.sortedWith(compareBy<Pair<String, ChangesetFileSummary>, String>(nameOrder) { it.first }
                .thenBy { it.second.id }).forEach { (name, file) ->
                add(ChangesetTreeRow.File(file, name, depth))
            }
        }
        visit(root, 0, "")
    })
}
