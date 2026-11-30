package com.bambouville.tessera.terminal

import java.io.File
import com.termux.terminal.TerminalEmulator
import com.termux.terminal.WcWidth
import com.termux.terminal.TerminalOutput
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test

class TerminalLinkDetectorTest {
    // Twin: TesseraArtifactsCoreTests/TerminalLinkDetectorTests.swift.
    private val expectedVectorCount = 353

    @Test fun sharedVectors() {
        val roots = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
        val file = roots.map { File(it, "SharedAssets/terminal-link-vectors.json") }.first { it.isFile }
        val vectors = JSONArray(file.readText())
        assertEquals(expectedVectorCount, vectors.length())
        var ran = 0
        for (index in 0 until vectors.length()) {
            val vector = vectors.getJSONObject(index)
            val text = vector.getString("text")
            val result = if (vector.optBoolean("validate")) TerminalLinkDetector.validate(text)
                else TerminalLinkDetector.find(text, vector.getInt("target"),
                    vector.optBoolean("truncatedStart"), vector.optBoolean("truncatedEnd"))
            val expected = if (vector.isNull("expected")) null else vector.getString("expected")
            val host = if (vector.isNull("host")) null else vector.getString("host")
            assertEquals(vector.getString("name"), expected, result?.target)
            assertEquals(vector.getString("name"), host, result?.displayHost)
            ran++
        }
        assertEquals(expectedVectorCount, ran)
    }

    @Test fun hostilePeriodsAreLinearWork() {
        val text = "https://" + ".".repeat(4000)
        val start = System.nanoTime()
        repeat(5) { assertNull(TerminalLinkDetector.find(text, 5)) }
        assertTrue((System.nanoTime() - start) / 1e9 < 2)
    }

    @Test fun unpairedSurrogatesAreRefused() {
        for (scalar in listOf('\uD800', '\uDFFF')) {
            val text = "https://example.com/a${scalar}b"
            assertNull(TerminalLinkDetector.validate(text))
            assertNull(TerminalLinkDetector.find(text, 5))
        }
    }

    @Test fun realEmulatorWrapAndScrollbackLookup() {
        val emulator = emulator(25, 3)
        feed(emulator, "http://localhost:5173/long/path?q=one#top\r\nnext\r\nlast\r\n")
        val first = -emulator.screen.activeTranscriptRows
        assertTrue(first < 0)
        for (row in listOf(first, first + 1)) {
            assertEquals("http://localhost:5173/long/path?q=one#top", terminalLinkAt(emulator, row, 5)?.target)
        }
        assertNull(terminalLinkAt(emulator, first - 1, 5))
        assertNull(terminalLinkAt(emulator, first, 25))
    }

    @Test fun realEmulatorWideAndCombiningPrefixesUseScalarOffsets() {
        for (prefix in listOf("漢", "e\u0301 ", "😀")) {
            val emulator = emulator(80, 3)
            feed(emulator, prefix + "https://example.com/a\r\nnext")
            assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, 2)?.target)
            assertNull(terminalLinkAt(emulator, 1, 1))
        }
    }

    @Test fun uncertainWideWrapRefusesBothRowsWithoutOfferingShortPrefix() {
        val emulator = emulator(25, 4)
        feed(emulator, "https://example.com/aaaa漢b")
        assertTrue(emulator.screen.getLineWrap(0))
        assertNull(terminalLinkAt(emulator, 0, 5))
        assertNull(terminalLinkAt(emulator, 1, 1))
    }

    @Test fun realSpaceBeforeASCIIWrapStillTerminatesTheLink() {
        val emulator = emulator(25, 4)
        feed(emulator, "https://example.com/aaaa abc")
        assertEquals("https://example.com/aaaa", terminalLinkAt(emulator, 0, 5)?.target)
        assertNull(terminalLinkAt(emulator, 1, 1))
    }

    @Test fun linkEndingBeforeAnUncertainJoinIsUnaffected() {
        val emulator = emulator(25, 4)
        feed(emulator, "https://a.x/ " + " ".repeat(12) + "漢b")
        assertEquals("https://a.x/", terminalLinkAt(emulator, 0, 5)?.target)
    }

    @Test fun realEmulatorKeepsZeroWidthSpaceAndJoinControlInTheRow() {
        for (scalar in listOf('\u200B', '\u200C')) {
            val emulator = emulator(80, 4)
            val text = "https://example.com/a${scalar}b"
            feed(emulator, text)
            // Both scalars are retained as zero-width cell contents by Termux.
            assertEquals(text, emulator.screen.getSelectedText(0, 0, 79, 0))
            assertNull(terminalLinkAt(emulator, 0, 5))
            assertNull(terminalLinkAt(emulator, 0, 21))
        }
    }

    @Test fun realEmulatorDoesNotInventANestedURLFromACroppedBody() {
        for (separatesBody in listOf(false, true)) {
            val emulator = emulator(80, 4)
            val prefix = "https://good.example/?q=" + "/".repeat(6000) + if (separatesBody) " " else ""
            val nested = "https://evil.example/a"
            feed(emulator, prefix + nested + " ")
            val pressed = prefix.length + 5 // This fixture is entirely ASCII.
            val row = pressed / 80 - emulator.screen.activeTranscriptRows
            val link = terminalLinkAt(emulator, row, pressed % 80)
            if (separatesBody) assertEquals(nested, link?.target) else assertNull(link)
        }
    }

    @Test fun evictedWrappedStartCannotOfferANestedURL() {
        val emulator = TerminalEmulator(SilentOutput(), 80, 4, 10, 20, 1000, null)
        feedEvictedBody(emulator, 999)
        assertEquals(996, emulator.screen.activeTranscriptRows)
        assertTrue(emulator.screen.getLineContinuesDroppedRow(-emulator.screen.activeTranscriptRows))
        val first = -emulator.screen.activeTranscriptRows
        assertTrue(emulator.screen.getSelectedText(0, first, 79, first).startsWith("/".repeat(10) + "https://evil.example/a"))
        assertNull(terminalLinkAt(emulator, first, 15))
    }

    @Test fun scaledEvictionStillRefusesButAnUnfilledTranscriptKeepsItsOldestURL() {
        val full = emulator(80, 4)
        feedEvictedBody(full, 99)
        assertNull(terminalLinkAt(full, -full.screen.activeTranscriptRows, 15))

        val fresh = emulator(80, 4)
        feed(fresh, "https://evil.example/a \r\n" + "\r\n".repeat(8))
        assertTrue(fresh.screen.activeTranscriptRows > 0)
        assertEquals("https://evil.example/a", terminalLinkAt(fresh, -fresh.screen.activeTranscriptRows, 15)?.target)
    }

    @Test fun capturedRowsCannotOfferACutShortOrigin() {
        // Twins of SwiftTerm's testARowFilledToTheEdgeBeforeAHardBreakMayBeACapturedWrap.
        for (text in listOf(
            "https://good.example.evil\r\n.example/a\r\n",
            "https://good.example.evi\r\n界.example/a\r\n",
        )) {
            val emulator = emulator(25, 4)
            feed(emulator, text)
            assertFalse(emulator.screen.getLineWrap(0))
            assertNull(terminalLinkAt(emulator, 0, 10))
            assertNull(terminalLinkAt(emulator, 1, 3))
        }
    }

    @Test fun aCapturedSeamAlsoMakesTheFollowingStartUncertain() {
        val emulator = emulator(25, 4)
        feed(emulator, "x".repeat(25) + "\r\nhttps://evil.example/a\r\n")
        assertNull(terminalLinkAt(emulator, 1, 10))
    }

    @Test fun aShortRowOrWhitespaceAtTheNextRowKeepsTheHardBoundary() {
        for ((text, target) in listOf(
            "https://good.example.evi\r\n.example/a\r\n" to "https://good.example.evi",
            "https://good.example.evil\r\n next\r\n" to "https://good.example.evil",
        )) {
            val emulator = emulator(25, 4)
            feed(emulator, text)
            assertEquals(target, terminalLinkAt(emulator, 0, 10)?.target)
            assertNull(terminalLinkAt(emulator, 1, 3))
        }
    }

    @Test fun aLinkEndingBeforeAnUncertainCapturedEdgeIsUnaffected() {
        val emulator = emulator(25, 4)
        feed(emulator, "https://a.x/ " + "x".repeat(12) + "\r\nnext\r\n")
        assertEquals("https://a.x/", terminalLinkAt(emulator, 0, 5)?.target)
    }

    @Test fun earlyWideWrapKeepsItsIdeographicSpaceDelimiter() {
        for (indent in listOf(59, 60)) {
            val emulator = emulator(80, 4)
            feed(emulator, " ".repeat(indent) + "https://good.example\u3000.evil.example/\r\n")
            assertTrue(emulator.screen.getLineWrap(0))
            assertEquals("https://good.example", terminalLinkAt(emulator, 0, indent + 10)?.target)
            if (indent == 60) {
                assertTrue(emulator.screen.getSelectedText(0, 1, 79, 1).startsWith("\u3000"))
                assertNull(terminalLinkAt(emulator, 1, 0))
            }
        }
    }

    @Test fun freshAlternateScreenKeepsItsFirstRowURL() {
        val emulator = emulator(80, 4)
        feed(emulator, "\u001b[?1049hhttps://example.com/a\r\n")
        assertFalse(emulator.screen.getLineContinuesDroppedRow(0))
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, 10)?.target)
    }

    @Test fun alternateScreenRetainsDroppedWrapProvenance() {
        val emulator = emulator(20, 4)
        feed(emulator, "\u001b[?1049h" + droppedLine() + "\r\n\r\n")
        assertTrue(emulator.screen.getSelectedText(0, 0, 19, 0).startsWith("/".repeat(10) + "https://"))
        assertTrue(emulator.screen.getLineContinuesDroppedRow(0))
        assertNull(terminalLinkAt(emulator, 0, 14))
        feed(emulator, "\u001b[2J\u001b[Hhttps://example.com/a")
        assertFalse(emulator.screen.getLineContinuesDroppedRow(0))
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, 10)?.target)
    }

    @Test fun aScrollRegionMarksItsNewTopWithoutMarkingFixedRows() {
        val emulator = emulator(20, 5)
        feed(emulator, "\u001b[?1049hfixed\u001b[2;4r\u001b[2;1H" + droppedLine() + "\r\n")
        assertFalse(emulator.screen.getLineContinuesDroppedRow(0))
        assertTrue(emulator.screen.getLineContinuesDroppedRow(1))
        assertTrue(emulator.screen.getSelectedText(0, 1, 19, 1).startsWith("/".repeat(10) + "https://"))
        assertNull(terminalLinkAt(emulator, 1, 14))
    }

    @Test fun deletingWrappedRowsPreservesDroppedPrefixProvenance() {
        val emulator = emulator(20, 4)
        feed(emulator, droppedLine() + "\u001b[H\u001b[2M")
        assertTrue(emulator.screen.getLineContinuesDroppedRow(0))
        assertNull(terminalLinkAt(emulator, 0, 14))
    }

    @Test fun reflowCannotForgetAnEvictedWrappedPrefix() {
        val emulator = TerminalEmulator(SilentOutput(), 80, 4, 10, 20, 1000, null)
        val prefix = "https://good.example/?q="
        feed(emulator, prefix + "/".repeat(330 - prefix.length) + "https://evil.example/a \r\n" +
            ("x".repeat(159) + "\r\n").repeat(499))
        assertEquals(996, emulator.screen.activeTranscriptRows)
        assertTrue(emulator.screen.getLineContinuesDroppedRow(-emulator.screen.activeTranscriptRows))
        assertNull(terminalLinkAt(emulator, -emulator.screen.activeTranscriptRows, 15))
        emulator.resize(160, 4, 10, 20)
        assertTrue(emulator.screen.activeTranscriptRows < 996)
        val first = -emulator.screen.activeTranscriptRows
        assertTrue(emulator.screen.getSelectedText(0, first, 159, first).startsWith("/".repeat(10) + "https://evil.example/a"))
        assertTrue(emulator.screen.getLineContinuesDroppedRow(first))
        assertNull(terminalLinkAt(emulator, first, 15))
    }

    @Test fun aFullTranscriptDoesNotInventDroppedWrapProvenance() {
        for (discardAnUnwrappedRow in listOf(false, true)) {
            val emulator = emulator(80, 4)
            feed(emulator, (if (discardAnUnwrappedRow) "old\r\n" else "") +
                "https://example.com/a" + "\r\n".repeat(99))
            assertEquals(96, emulator.screen.activeTranscriptRows)
            val first = -emulator.screen.activeTranscriptRows
            assertFalse(emulator.screen.getLineContinuesDroppedRow(first))
            assertEquals("https://example.com/a", terminalLinkAt(emulator, first, 10)?.target)
        }
    }

    @Test fun alternateWidthShrinkReflowsInsteadOfKeepingHiddenCells() {
        val emulator = emulator(80, 4)
        val target = "https://good.example.evil.example/a"
        feed(emulator, "\u001b[?1049h" + target)
        emulator.resize(25, 4, 10, 20)
        assertTrue(emulator.screen.getLineWrap(0))
        assertEquals("https://good.example.evil", emulator.screen.getSelectedText(0, 0, 24, 0))
        assertEquals(target, terminalLinkAt(emulator, 0, 10)?.target)
    }

    @Test fun unknownVerticalDividersRefuseOnlyPaneEdgeCandidates() {
        // Twin: ArtifactTerminalLinkTests.testTouchLookupRefusesUnknownPaneEdgesButKeepsFittingLinks.
        for (border in listOf("│", "┃", "║", "├", "┤", "┼", "┣", "┫", "╋", "╠", "╣", "╬",
            "\u001b(0x\u001b(B", "\u001b(0t\u001b(B", "\u001b(0u\u001b(B", "\u001b(0n\u001b(B")) {
            val emulator = emulator(80, 4)
            feed(emulator, "https://good.example.evil" + border + "right\r\n" +
                ".example/a".padEnd(25) + "│right\r\n")
            assertNull(terminalLinkAt(emulator, 0, 10))
            // The fragment itself is valid; refusing it requires pane evidence.
            assertEquals("https://good.example.evil", TerminalLinkDetector.find("https://good.example.evil", 10)?.target)
            feed(emulator, "\u001b[2J\u001b[H" + "https://example.com/a".padEnd(25) + border + "right\r\n")
            assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, 10)?.target)
        }
    }

    @Test fun aNewURLBelowAFullPaneRowIsIndependent() {
        val emulator = emulator(80, 4)
        feed(emulator, "x".repeat(25) + "│right\r\n" + "https://evil.example/a".padEnd(25) + "│right\r\n")
        assertEquals("https://evil.example/a", terminalLinkAt(emulator, 1, 10)?.target)
    }

    @Test fun knownPaneBoundsProtectCanvasesWithoutVisibleDividers() {
        for (left in listOf(0, 26)) {
            val emulator = emulator(80, 4)
            feed(emulator, " ".repeat(left) + "https://good.example.evil right\r\n" +
                " ".repeat(left) + ".example/a".padEnd(25) + " right\r\n")
            val panes = listOf(TerminalLinkPane(left, 0, 25, 4))
            assertEquals("https://good.example.evil", terminalLinkAt(emulator, 0, left + 10)?.target)
            assertNull(terminalLinkAt(emulator, 0, left + 10, panes))
            feed(emulator, "\u001b[2J\u001b[H" + " ".repeat(left) + "https://example.com/a".padEnd(25) + " right\r\n")
            assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, left + 10, panes)?.target)
        }
    }

    @Test fun markdownPipesAreNotPaneDividers() {
        val emulator = emulator(80, 4)
        feed(emulator, "| https://example.com/a |\r\n")
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, 10)?.target)
    }

    @Test fun clearingHistoryRetainsAVisibleWrappedPrefixesProvenance() {
        val emulator = emulator(20, 4)
        feed(emulator, droppedLine() + "\r\n\r\n")
        assertTrue(emulator.screen.activeTranscriptRows > 0)
        emulator.clearScrollback()
        assertEquals(0, emulator.screen.activeTranscriptRows)
        assertTrue(emulator.screen.getLineContinuesDroppedRow(0))
        assertNull(terminalLinkAt(emulator, 0, 14))
    }

    @Test fun aMarkedRegionStartCannotJoinAnUnrelatedFixedRow() {
        val emulator = emulator(20, 5)
        feed(emulator, "\u001b[?1049hhttps://good.example\u001b[2;4r\u001b[2;1H" + droppedLine() + "\r\n")
        emulator.screen.setLineWrap(0)
        assertTrue(emulator.screen.getLineContinuesDroppedRow(1))
        assertNull(terminalLinkAt(emulator, 1, 14))
        assertNull(terminalLinkAt(emulator, 0, 10))
    }

    @Test fun alternateHeightShrinkRebuildsTheRingBeforeRetainingProvenance() {
        val emulator = emulator(20, 4)
        feed(emulator, "\u001b[?1049h" + droppedLine())
        emulator.resize(20, 2, 10, 20)
        assertTrue(emulator.screen.getSelectedText(0, 0, 19, 0).startsWith("/".repeat(10) + "https://"))
        assertTrue(emulator.screen.getLineContinuesDroppedRow(0))
        assertNull(terminalLinkAt(emulator, 0, 14))
    }

    @Test fun visibleDividersOutrankStalePaneGeometry() {
        val emulator = emulator(80, 4)
        feed(emulator, "https://good.example.evil│right\r\n" + ".example/a".padEnd(25) + "│right\r\n")
        assertNull(terminalLinkAt(emulator, 0, 10, listOf(TerminalLinkPane(0, 0, 50, 4))))
    }

    @Test fun isolatedTablesMarkdownAndPipelinesKeepFullyVisibleLinks() {
        for (text in listOf("│ https://example.com/a │", "| https://example.com/a |", "curl https://example.com/a|jq")) {
            val emulator = emulator(80, 4)
            feed(emulator, text + "\r\n")
            assertEquals(text, "https://example.com/a", terminalLinkAt(emulator, 0, 10)?.target)
        }
    }

    @Test fun continuingASCIIDividersUseTheCanvasSeamRule() {
        for ((upper, lower, expected) in listOf(
            Triple("https://good.example.evil", ".example/a", null),
            Triple("https://good.example.evi ", "界.example/a", null),
            Triple("https://good.example.evi ", ".example/a", "https://good.example.evi"),
            Triple("https://good.example.evil", " next", "https://good.example.evil"),
        )) {
            val emulator = emulator(80, 4)
            val lowerWidth = lower.codePoints().toArray().sumOf { WcWidth.width(it) }
            feed(emulator, upper + "|right\r\n" + lower + " ".repeat(25 - lowerWidth) + "|right\r\n")
            assertEquals(upper + " / " + lower, expected, terminalLinkAt(emulator, 0, 10)?.target)
        }
        val emulator = emulator(80, 4)
        feed(emulator, "x".repeat(25) + "|right\r\n" + "https://evil.example/a".padEnd(25) + "|right\r\n")
        assertEquals("https://evil.example/a", terminalLinkAt(emulator, 1, 10)?.target)
    }

    @Test fun realCanvasWrapsWinOverLoneOrPreviousRowDividers() {
        for (lead in listOf("", "│ prior\r\n")) {
            val emulator = emulator(27, 4)
            feed(emulator, lead + "│ https://good.example.evilb ")
            val row = if (lead.isEmpty()) 0 else 1
            val expected = "https://good.example.evilb"
            assertTrue(emulator.screen.getLineWrap(row))
            assertEquals(expected, terminalLinkAt(emulator, row, 10)?.target)
            val bounded = terminalLinkAt(emulator, row, 10, listOf(TerminalLinkPane(1, 0, 26, 4)))?.target
            assertTrue("A known pane must not shorten a real canvas wrap", bounded == null || bounded == expected)
        }
        val padded = emulator(27, 4)
        feed(padded, "│ https://example.com/a    next")
        assertEquals("https://example.com/a", terminalLinkAt(padded, 0, 10, listOf(TerminalLinkPane(1, 0, 26, 4)))?.target)
        val edge = emulator(27, 4)
        feed(edge, "│ https://example.com/aaaaa next")
        assertEquals("https://example.com/aaaaa", terminalLinkAt(edge, 0, 10, listOf(TerminalLinkPane(1, 0, 26, 4)))?.target)
        val neighbour = emulator(80, 4)
        feed(neighbour, "ordinary".padEnd(25) + "│" + "x".repeat(54) +
            "https://example.com/a".padEnd(25) + "│right")
        assertEquals("https://example.com/a", terminalLinkAt(neighbour, 1, 10, listOf(TerminalLinkPane(0, 0, 25, 4)))?.target)
        val emulator = emulator(27, 4)
        feed(emulator, "x│https://good.example/aaaay│https://example.com/a ")
        assertTrue(emulator.screen.getLineWrap(0))
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 1, 10)?.target)
    }

    @Test fun inferredPaneStartDoesNotBorrowNeighborCanvasUncertainty() {
        val emulator = emulator(80, 4)
        feed(emulator, "ordinary".padEnd(25) + "│" + "x".repeat(54) + "\r\n" +
            "https://example.com/a".padEnd(25) + "│right\r\n")
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 1, 10)?.target)
    }

    @Test fun cornersAndArrowsContinuePaneBorders() {
        val corners = (0x250C..0x251B).map { it.toChar().toString() } +
            (0x2552..0x255D).map { it.toChar().toString() } + (0x256D..0x2570).map { it.toChar().toString() }
        val pairs = corners.map { it to "│" } + listOf("←", "→", "↑", "↓").map { "│" to it }
        for ((upper, lower) in pairs) {
            val emulator = emulator(80, 4)
            feed(emulator, "https://good.example.evil" + upper + "right\r\n" + ".example/a".padEnd(25) + lower + "right")
            assertNull(upper + lower, terminalLinkAt(emulator, 0, 10))
        }
    }

    @Test fun bothRowsOfUnpaddedTablesRemainLinks() {
        for (indent in listOf("", "  ")) for (border in listOf("|", "│")) {
            val emulator = emulator(80, 4)
            feed(emulator, indent + border + "https://example.com/a" + border + "\r\n" +
                indent + border + "https://example.com/b" + border)
            for (row in 0..1) assertEquals(indent + border, "https://example.com/" + if (row == 0) "a" else "b",
                terminalLinkAt(emulator, row, 10)?.target)
        }
    }

    @Test fun canvasEdgeBordersButNotFreshSchemesAreContinuations() {
        val emulator = emulator(80, 4)
        val edge = "https://example.com/" + "a".repeat(59)
        assertEquals(79, edge.length)
        feed(emulator, edge + "|\r\n" + "tail".padEnd(79) + "|")
        assertNull(terminalLinkAt(emulator, 0, 10))
        for (lower in listOf("│not continuation", "https://")) {
            feed(emulator, "\u001b[2J\u001b[Hhttps://good.example.evil│right\r\n" + lower.padEnd(25) + "│right")
            assertEquals(lower, "https://good.example.evil", terminalLinkAt(emulator, 0, 10)?.target)
        }
    }

    @Test fun firstAndLastRowPipelinesHaveNoOutsideNeighbours() {
        for (row in listOf(0, 3)) {
            val emulator = emulator(80, 4)
            feed(emulator, "\u001b[${row + 1};1Hhttps://example.com/a|jq")
            assertEquals("https://example.com/a", terminalLinkAt(emulator, row, 10)?.target)
        }
    }

    @Test fun osc8TargetsAreNotRetainedOrDispatched() {
        for ((label, target, expected) in listOf(
            Triple("https://example.com/safe", "https://example.com/action?confirm=1", "https://example.com/safe"),
            Triple("https://example.com/a", "https://example.com/a", "https://example.com/a"),
            Triple("PR #12", "https://example.com/pr/12", null),
        )) {
            val emulator = emulator(80, 4)
            feed(emulator, "\u001b]8;;" + target + "\u0007" + label + "\u001b]8;;\u0007")
            assertEquals(label, emulator.screen.getSelectedText(0, 0, 79, 0))
            assertEquals(expected, terminalLinkAt(emulator, 0, 1)?.target)
        }
    }

    @Test fun lastColumnBordersRefuseShortenedHostsButKeepShortBoxLinks() {
        val emulator = emulator(30, 4)
        feed(emulator, "https://good.example.evil.abc".padEnd(29) + "│\r\n" + ".example/a".padEnd(29) + "│")
        assertNull(terminalLinkAt(emulator, 0, 5))
        feed(emulator, "\u001b[2J\u001b[H│" + "https://example.com/a".padEnd(28) + "│\r\n│" + "ordinary".padEnd(28) + "│")
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 0, 5)?.target)
    }

    @Test fun shortLinksOnHugeLogicalLinesUseABoundedWindow() {
        val emulator = emulator(300, 500)
        feed(emulator, "x ".repeat(66000) + "https://example.com/a ")
        val start = System.nanoTime()
        assertEquals("https://example.com/a", terminalLinkAt(emulator, 440, 5)?.target)
        assertTrue((System.nanoTime() - start) / 1e9 < 2)
    }

    @Test fun overlongURLBodiesRemainRefusedInTheBoundedWindow() {
        val emulator = emulator(300, 500)
        feed(emulator, "https://example.com/" + "a".repeat(132000))
        for (row in listOf(0, 220, 440)) assertNull(terminalLinkAt(emulator, row, 5))
    }

    private fun droppedLine() = "https://good.example/?q=" + "/".repeat(26) + "https://evil.example/a now"

    private fun feedEvictedBody(emulator: TerminalEmulator, newlines: Int) {
        val prefix = "https://good.example/?q="
        feed(emulator, prefix + "/".repeat(330 - prefix.length) + "https://evil.example/a " + "\r\n".repeat(newlines))
    }

    private fun emulator(columns: Int, rows: Int) = TerminalEmulator(SilentOutput(), columns, rows, 10, 20, maxOf(100, rows), null)
    private fun feed(emulator: TerminalEmulator, text: String) {
        val bytes = text.toByteArray(); emulator.append(bytes, bytes.size)
    }

    private class SilentOutput : TerminalOutput() {
        override fun write(data: ByteArray, offset: Int, count: Int) = Unit
        override fun titleChanged(oldTitle: String?, newTitle: String?) = Unit
        override fun hostDirectoryChanged(uri: String?) = Unit
        override fun onCopyTextToClipboard(text: String?) = Unit
        override fun onPasteTextFromClipboard() = Unit
        override fun onBell() = Unit
        override fun onColorsChanged() = Unit
    }
}
