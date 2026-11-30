package com.bambouville.tessera.terminal

import com.termux.terminal.TerminalEmulator
import com.termux.terminal.WcWidth

/** Content bounds within a live whole-window canvas, in terminal cells. */
data class TerminalLinkPane(val x: Int, val y: Int, val columns: Int, val rows: Int)

/** Reads once per press, never on the draw path. No OSC 8 payload is retained by this emulator. */
internal fun terminalLinkAt(emulator: TerminalEmulator, row: Int, column: Int, panes: List<TerminalLinkPane> = emptyList()): TerminalLinkDetector.Link? {
    val screen = emulator.screen
    val firstRow = -screen.activeTranscriptRows
    val lastRow = emulator.mRows - 1
    if (row !in firstRow..lastRow || column !in 0 until emulator.mColumns) return null
    val pane = panes.firstOrNull {
        it.x >= 0 && it.y >= 0 && it.columns > 0 && it.rows > 0 &&
            it.x + it.columns <= emulator.mColumns && it.y + it.rows <= emulator.mRows &&
            column in it.x until it.x + it.columns && row in it.y until it.y + it.rows
    }
    val dividers = dividerColumns(screen.getSelectedText(0, row, emulator.mColumns - 1, row), emulator.mColumns)
    val before = if (row > firstRow) dividerColumns(screen.getSelectedText(0, row - 1, emulator.mColumns - 1, row - 1), emulator.mColumns) else emptyList()
    val after = if (row < lastRow) dividerColumns(screen.getSelectedText(0, row + 1, emulator.mColumns - 1, row + 1), emulator.mColumns) else emptyList()
    val structural = dividers.filter { it in before || it in after }
    val left = structural.lastOrNull { it < column }?.plus(1) ?: 0
    val right = structural.firstOrNull { it >= column } ?: emulator.mColumns
    // A lone glyph cannot override known geometry or a real canvas wrap.
    if (pane != null && left <= pane.x && right >= pane.x + pane.columns &&
        (pane.x != 0 || pane.columns != emulator.mColumns || pane.y != 0 || pane.rows != emulator.mRows)) {
        return terminalLinkInPane(emulator, row, column, pane)
    }
    if (inferredSeamRefuses(emulator, row, column)) return null
    // Collect outwards from the press. Never walk to the ends of an entire
    // logical line: scrollback may contain megabytes on that one line.
    fun chunk(index: Int): Pair<IntArray, Boolean> {
        var text = screen.getSelectedText(0, index, emulator.mColumns - 1, index)
        // Termux cannot distinguish a typed final space from wide-wrap
        // padding. Keep the existing uncertain-join refusal for either case.
        val uncertain = index < lastRow && screen.getLineWrap(index) &&
            !screen.getLineContinuesDroppedRow(index + 1) && text.endsWith(' ') &&
            screen.getSelectedText(emulator.mColumns - 1, index, emulator.mColumns - 1, index) == " " &&
            screen.getSelectedText(0, index + 1, 0, index + 1).let {
                it.isNotEmpty() && WcWidth.width(it.codePointAt(0)) == 2
            }
        if (uncertain) text = text.dropLast(1)
        return text.codePoints().toArray() to uncertain
    }
    val (pressed, pressedUncertain) = chunk(row)
    var cell = 0
    var pressedTarget = -1
    for ((offset, scalar) in pressed.withIndex()) {
        val width = WcWidth.width(scalar).coerceAtLeast(0)
        if (column in cell until cell + width) { pressedTarget = offset; break }
        cell += width
    }
    if (pressedTarget < 0) return null
    val from = (pressedTarget - 2048).coerceAtLeast(0)
    val to = (pressedTarget + 2049).coerceAtMost(pressed.size)
    val window = pressed.sliceArray(from until to).toMutableList()
    val uncertain = mutableListOf<Int>()
    if (pressedUncertain && to == pressed.size) uncertain += window.size
    var target = pressedTarget - from
    var first = row
    var last = row
    var startCut = from > 0
    var endCut = to < pressed.size
    while (!startCut && target < 2048 && first > firstRow &&
        !screen.getLineContinuesDroppedRow(first) && screen.getLineWrap(first - 1)) {
        val (previous, seam) = chunk(first - 1)
        val begin = (previous.size - (2048 - target)).coerceAtLeast(0)
        val kept = previous.sliceArray(begin until previous.size).toList()
        window.addAll(0, kept)
        for (index in uncertain.indices) uncertain[index] += kept.size
        if (seam) uncertain += kept.size
        target += kept.size
        first--
        startCut = begin > 0
    }
    while (!endCut && window.size - target < 2049 && last < lastRow &&
        !screen.getLineContinuesDroppedRow(last + 1) && screen.getLineWrap(last)) {
        val (next, seam) = chunk(last + 1)
        val count = next.size.coerceAtMost(2049 - (window.size - target))
        window.addAll(next.take(count))
        if (seam && count == next.size) uncertain += window.size
        last++
        endCut = count < next.size
    }
    val scalars = window.toIntArray()
    val context = String(scalars, 0, scalars.size)
    // Keep a neighbouring pane's canvas-edge heuristic out of this pane.
    // Actual crops, wrapped predecessors and dropped prefixes remain intact.
    val ownStart = first == row && !startCut && structural.any { it in before } &&
        (first == firstRow || !screen.getLineWrap(first - 1))
    val truncatedStart = startCut || screen.getLineContinuesDroppedRow(first) ||
        (first > firstRow && (screen.getLineWrap(first - 1) ||
            (!ownStart && mayBeUnflaggedSoftWrap(emulator, first - 1, first))))
    val truncatedEnd = endCut ||
        (last < lastRow && (screen.getLineWrap(last) || mayBeUnflaggedSoftWrap(emulator, last, last + 1)))
    val match = TerminalLinkDetector.findMatch(context, target, truncatedStart, truncatedEnd) ?: return null
    if (uncertain.any { it > match.start && it < match.end }) return null
    return match.link
}

// tmux captures end every physical row with CRLF. A filled row followed by
// nonblank text may have lost its wrap flag; neither side is a certain edge.
private fun mayBeUnflaggedSoftWrap(emulator: TerminalEmulator, upper: Int, lower: Int): Boolean {
    val screen = emulator.screen
    if (screen.getLineWrap(upper)) return false
    val first = screen.getSelectedText(0, lower, 0, lower)
    if (first.isEmpty()) return false
    val scalar = first.codePointAt(0)
    if (scalar == 0 || linkCellWhitespace(scalar)) return false
    var column = 0
    var reach = 0
    for (value in screen.getSelectedText(0, upper, emulator.mColumns - 1, upper).codePoints().toArray()) {
        val width = WcWidth.width(value).coerceAtLeast(0)
        column += width
        if (width > 0 && value != 0 && !linkCellWhitespace(value)) reach = column
    }
    return reach >= emulator.mColumns ||
        (reach == emulator.mColumns - 1 && WcWidth.width(scalar) == 2)
}

private fun linkCellWhitespace(scalar: Int): Boolean =
    scalar in 0x09..0x0D || scalar == 0x20 || scalar == 0x85 || scalar == 0xA0 || scalar == 0x1680 ||
        scalar in 0x2000..0x200A || scalar == 0x2028 || scalar == 0x2029 || scalar == 0x202F ||
        scalar == 0x205F || scalar == 0x3000

// tmux's pane-border-lines single (ACS x/t/u/n), heavy and double,
// including junctions carrying a vertical border through this row.
// Pipes count only with adjacent-row evidence and the canvas seam rule.
private fun dividerScalar(scalar: Int): Boolean = scalar in 0x250C..0x251B ||
    scalar in 0x2552..0x255D || scalar in 0x256D..0x2570 || scalar in 0x2190..0x2193 ||
    scalar in intArrayOf(0x7C,0x2502,0x2503,0x2551,0x251C,0x2524,0x253C,
        0x2523,0x252B,0x254B,0x2560,0x2563,0x256C)

private fun startsWebURL(text: String): Boolean {
    val prefix = text.codePoints().limit(8).toArray()
    return listOf(7, 8).any { count -> prefix.size >= count &&
        TerminalLinkDetector.validate(String(prefix, 0, count) + "a") != null }
}

private fun continuesPaneText(text: String): Boolean = beginsPaneText(text) &&
    !dividerScalar(text.codePointAt(0)) && !startsWebURL(text)

private fun lastContentIsDivider(text: String): Boolean =
    text.codePoints().toArray().lastOrNull { WcWidth.width(it) > 0 && !linkCellWhitespace(it) }
        ?.let(::dividerScalar) == true

private fun dividerColumns(text: String, columns: Int): List<Int> {
    val dividers = mutableListOf<Int>()
    var column = 0
    for (scalar in text.codePoints().toArray()) {
        if (column < columns && dividerScalar(scalar)) dividers += column
        column += WcWidth.width(scalar).coerceAtLeast(0)
    }
    return dividers
}

private data class PaneText(val scalars: IntArray, val end: Int, val target: Int) {
    val text: String get() = String(scalars, 0, end)
}

private fun paneReach(value: String): Int {
    var column = 0
    var end = 0
    for (scalar in value.codePoints().toArray()) {
        val width = WcWidth.width(scalar).coerceAtLeast(0)
        column += width
        if (width > 0 && scalar != 0 && !linkCellWhitespace(scalar)) end = column
    }
    return end
}

private fun beginsPaneText(value: String): Boolean = value.isNotEmpty() &&
    value.codePointAt(0) != 0 && !linkCellWhitespace(value.codePointAt(0))

private fun paneText(emulator: TerminalEmulator, row: Int, column: Int, left: Int, right: Int): PaneText {
    val scalars = emulator.screen.getSelectedText(left, row, right - 1, row).codePoints().toArray()
    var end = scalars.size
    while (end > 0 && linkCellWhitespace(scalars[end - 1])) end--
    var cell = left
    var target = -1
    for (index in 0 until end) {
        val width = WcWidth.width(scalars[index]).coerceAtLeast(0)
        if (column in cell until cell + width) target = index
        cell += width
    }
    return PaneText(scalars, end, target)
}

private fun findPaneText(current: PaneText, start: Boolean, end: Boolean): TerminalLinkDetector.Link? {
    if (current.target < 0) return null
    val from = (current.target - 2048).coerceAtLeast(0)
    val to = (current.target + 2049).coerceAtMost(current.end)
    return TerminalLinkDetector.find(String(current.scalars, from, to - from), current.target - from,
        start || from > 0, end || to < current.end)
}

private fun terminalLinkInPane(
    emulator: TerminalEmulator, row: Int, column: Int, pane: TerminalLinkPane,
): TerminalLinkDetector.Link? {
    val screen = emulator.screen
    val right = pane.x + pane.columns
    fun text(at: Int): String = screen.getSelectedText(pane.x, at, right - 1, at)
    val current = paneText(emulator, row, column, pane.x, right)
    val after = if (row + 1 < pane.y + pane.rows) text(row + 1) else ""
    val contentEnd = paneReach(current.text)
    if (right == emulator.mColumns && contentEnd >= pane.columns && screen.getLineWrap(row)) {
        return terminalLinkAt(emulator, row, column)
    }
    val truncatedEnd = continuesPaneText(after) && (contentEnd >= pane.columns ||
        (contentEnd == pane.columns - 1 && WcWidth.width(after.codePointAt(0)) == 2))
    val before = if (row > pane.y) text(row - 1) else ""
    val truncatedStart = screen.getLineContinuesDroppedRow(row) ||
        (continuesPaneText(current.text) && !lastContentIsDivider(before) && paneReach(before) > 0 && (paneReach(before) >= pane.columns ||
            (paneReach(before) == pane.columns - 1 && WcWidth.width(current.scalars[0]) == 2)))
    return findPaneText(current, truncatedStart, truncatedEnd)
}

private fun inferredSeamRefuses(emulator: TerminalEmulator, row: Int, column: Int): Boolean {
    val screen = emulator.screen
    val currentBorders = dividerColumns(screen.getSelectedText(0, row, emulator.mColumns - 1, row), emulator.mColumns)
    for (isEnd in listOf(true, false)) {
        val adjacent = row + if (isEnd) 1 else -1
        if (adjacent !in -screen.activeTranscriptRows until emulator.mRows) continue
        val adjacentBorders = dividerColumns(screen.getSelectedText(0, adjacent, emulator.mColumns - 1, adjacent), emulator.mColumns)
        val borders = currentBorders.filter { it in adjacentBorders }
        val left = borders.lastOrNull { it < column }?.plus(1) ?: 0
        val right = borders.firstOrNull { it >= column } ?: emulator.mColumns
        if (left == 0 && right == emulator.mColumns) continue
        val current = paneText(emulator, row, column, left, right)
        val other = screen.getSelectedText(left, adjacent, right - 1, adjacent)
        val uncertain = if (isEnd) {
            // Canvas-edge wraps keep their column-0 origin in normal lookup.
            if (right == emulator.mColumns) continue
            continuesPaneText(other) && (paneReach(current.text) >= right - left ||
                (paneReach(current.text) == right - left - 1 && WcWidth.width(other.codePointAt(0)) == 2))
        } else {
            if ((left == 0 || right == emulator.mColumns) && screen.getLineWrap(adjacent)) continue
            TerminalLinkDetector.find(current.text, 0) != null && !startsWebURL(current.text) &&
                !lastContentIsDivider(other) && paneReach(other) > 0 &&
                (paneReach(other) >= right - left ||
                    (paneReach(other) == right - left - 1 && WcWidth.width(current.scalars[0]) == 2))
        }
        if (uncertain && TerminalLinkDetector.find(current.text, current.target) != null &&
            findPaneText(current, !isEnd, isEnd) == null) return true
    }
    return false
}
