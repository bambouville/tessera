package com.termux.view;

import com.termux.terminal.WcWidth;
import org.junit.Test;
import static org.junit.Assert.*;

public class TerminalSymbolFallbackTest {
    // Boundary and ordinary-symbol cases must match SwiftTerm's TerminalSymbolFallbackTests.swift.
    @Test public void includesAllThreePrivateUseRanges() {
        for (int cp : new int[]{0xE000, 0xF8FF, 0xF0000, 0xFFFFD, 0x100000, 0x10FFFD}) {
            assertTrue(Integer.toHexString(cp), TerminalSymbolFallback.shouldSubstitute(cp, 1, false, true));
        }
    }

    @Test public void excludesRangeNeighborsAndNoncharacters() {
        for (int cp : new int[]{-1, 0xDFFF, 0xF900, 0xEFFFF, 0xFFFFE, 0xFFFFF, 0x10FFFE, 0x10FFFF, 0x110000}) {
            assertFalse(Integer.toHexString(cp), TerminalSymbolFallback.shouldSubstitute(cp, 1, false, true));
        }
    }

    @Test public void preservesEveryOrdinaryCodePointInTheSymbolsFont() {
        for (int cp : new int[]{0x23FB, 0x23FC, 0x23FD, 0x23FE, 0x2630, 0x2665, 0x26A1,
                0x276C, 0x276D, 0x276E, 0x276F, 0x2770, 0x2771, 0x2B58}) {
            assertFalse(Integer.toHexString(cp), TerminalSymbolFallback.shouldSubstitute(cp, 1, false, true));
            assertFalse(Integer.toHexString(cp), TerminalSymbolFallback.shouldSubstitute(cp, 1, true, true));
        }
    }

    @Test public void selectedFaceOwnsItsGlyphsIncludingClassicPowerline() {
        for (int cp : new int[]{0xE0A0, 0xE0A1, 0xE0A2, 0xE0B0, 0xE0B1, 0xE0B2, 0xE0B3,
                0xE0B6, 0xE725, 0xF09B, 0xF418, 0xF0001}) {
            assertFalse(Integer.toHexString(cp), TerminalSymbolFallback.shouldSubstitute(cp, 1, true, true));
            assertTrue(Integer.toHexString(cp), TerminalSymbolFallback.shouldSubstitute(cp, 1, false, true));
            assertEquals(1, WcWidth.width(cp));
        }
    }

    @Test public void doesNotReplaceAMissingGlyphWithAnotherMissingGlyph() {
        assertFalse(TerminalSymbolFallback.shouldSubstitute(0xE000, 1, false, false));
        assertFalse(TerminalSymbolFallback.shouldSubstitute(0xE000, 1, true, false));
    }

    @Test public void allowedCellsDependsOnAnExistingBlankNeighbor() {
        assertEquals(2, TerminalSymbolFallback.allowedCells(1, true, true));
        assertEquals(1, TerminalSymbolFallback.allowedCells(1, false, true));
        assertEquals(1, TerminalSymbolFallback.allowedCells(1, true, false));
        assertEquals(3, TerminalSymbolFallback.allowedCells(2, true, true));
    }

    @Test public void scaleAndPlacementMatchTheFork() {
        // cp, columns, exists, blank, w,h,advance,ascent,descent,minX,minY,maxX,maxY,bleed,sx,sy,x,baseline.
        // Literal tables must match SwiftTerm's TerminalSymbolFallbackTests.swift.
        double[][] cases = {
            {0xE0A0, 1, 1, 0, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 0.6, 0, 9.4},
            {0xE0A0, 1, 1, 1, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 1, 1, 0, 7},
            {0xE0A0, 1, 0, 1, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 0.6, 0, 9.4},
            {0xF0001, 1, 1, 0, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 0.6, 0, 9.4},
            {0xE725, 1, 1, 1, 8, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.8, 0.8, 0, 8.2},
            {0xF09B, 2, 1, 0, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 1, 1, 0, 7},
            {0xF418, 1, 1, 0, 24, 26, 20, 16, 4, 0, -4, 20, 16, 0, 1, 1, 0, 7},
            {0xE0B0, 1, 1, 1, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 1.3, 0, 5.2},
            {0xE0D7, 1, 0, 0, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 1.3, 0, 5.2},
            {0xE0D8, 1, 1, 0, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 0.6, 0, 9.4},
            {0xE0AF, 1, 1, 0, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 0.6, 0, 9.4},
            {0xE0B0, 2, 1, 1, 12, 26, 20, 16, 4, 0, -4, 20, 16, 0, 1.2, 1.3, 0, 5.2},
            {0xF09B, 1, 1, 0, 12, 10, 20, 16, 4, 0, -4, 20, 16, 0, 0.6, 0.6, 0, 1.4},
            {0xE0B0, 1, 1, 0, 1200, 2600, 2048, 1638, 410, -123, -421, 1325, 1649, 0.5, 0.829419889503, 1.25652173913, 101.518646409, 528.495652174},
            {0xE0B2, 1, 1, 0, 1200, 2600, 2048, 1638, 410, 723, -421, 2171, 1649, 0.5, 0.829419889503, 1.25652173913, -600.17058011, 528.495652174},
            {0xE0B8, 1, 1, 0, 1200, 2600, 2048, 1638, 410, -103, -420, 2047, 1648, 0.5, 0.558604651163, 1.25773694391, 57.0362790698, 527.749516441},
            {0xE0CE, 1, 1, 0, 1200, 2600, 2048, 1638, 410, 0, -358, 2047, 1586, 0.5, 0.586712261847, 1.33796296296, -0.5, 478.490740741},
            {0xEE04, 1, 1, 0, 1200, 2600, 2048, 1638, 410, -102, -278, 2150, 1506, 0.5, 0.532859680284, 0.532859680284, 54.351687389, 972.824156306},
            {0xEE04, 1, 1, 1, 1200, 2600, 2048, 1638, 410, -102, -278, 2150, 1506, 0.5, 1, 1, 102, 686},
            {0xEE04, 1, 1, 0, 12, 26, 20, 16, 4, 0, 0, 0, 0, 0.5, 0.6, 0.6, 0, 9.4},
            {0xE0B0, 1, 1, 0, 12, 26, 20, 16, 4, 0, 0, 0, 0, 0.5, 0.6, 1.3, 0, 5.2},
            {0xE0B2, 1, 1, 0, 12, 26, 20, 16, 4, 1, -4, 1, 16, 0.5, 0.6, 1.3, 0, 5.2},
            {0xEE04, 1, 1, 0, 12, 26, 20, 16, 4, -1, 0, 21, 0, 0.5, 0.6, 0.6, 0, 9.4},
        };
        for (double[] c : cases) {
            int cp = (int) c[0];
            double x = TerminalSymbolFallback.scaleX(cp, (int) c[1], c[2] != 0, c[3] != 0, c[4], c[6],
                c[9], c[10], c[11], c[12], c[13]);
            double y = TerminalSymbolFallback.scaleY(cp, x, c[5], c[7], c[8], c[9], c[10], c[11], c[12], c[13]);
            assertEquals(c[14], x, 0.00001);
            assertEquals(c[15], y, 0.00001);
            assertEquals(c[16], TerminalSymbolFallback.offsetX(cp, x, c[9], c[10], c[11], c[12], c[13]), 0.00001);
            assertEquals(c[17], TerminalSymbolFallback.baseline(cp, y, c[5], c[7], c[8], c[9], c[10], c[11], c[12], c[13]), 0.00001);
        }
    }

    @Test public void onlySingleScalarCellsCanSubstitute() {
        // cp, scalarCount, ownGlyph, symbolsGlyph, expected. Mirror the Swift decision table.
        int[][] cases = {
            {0xF09B, 1, 0, 1, 1},
            {0xF09B, 2, 0, 1, 0},
            {0xF0001, 2, 0, 1, 0},
            {0xF09B, 0, 0, 1, 0},
            {0x23FB, 1, 0, 1, 0},
            {0xE0B0, 1, 1, 1, 0},
            {0xE000, 1, 0, 0, 0},
            {0xE000, 1, 1, 0, 0}
        };
        for (int[] c : cases) {
            assertEquals(c[4] != 0, TerminalSymbolFallback.shouldSubstitute(c[0], c[1], c[2] != 0, c[3] != 0));
        }
    }
    @org.junit.Test public void contentCacheStaysBoundedAndAnswersSurviveClear() {
        TerminalSymbolCache<Boolean> cache = new TerminalSymbolCache<>();
        for (int i = 0; i < TerminalSymbolFallback.SYMBOL_CACHE_CAPACITY * 3; i++) {
            int key = TerminalSymbolFallback.PRIVATE_USE_BMP_START + i;
            cache.put(key, i % 2 == 0);
            org.junit.Assert.assertTrue(cache.size() <= TerminalSymbolFallback.SYMBOL_CACHE_CAPACITY);
            org.junit.Assert.assertEquals(i % 2 == 0, cache.get(key));
        }
        cache.put(TerminalSymbolFallback.PRIVATE_USE_BMP_START, true);
        org.junit.Assert.assertEquals(true, cache.get(TerminalSymbolFallback.PRIVATE_USE_BMP_START));
        cache.put(TerminalSymbolFallback.PRIVATE_USE_BMP_START + 1, false);
        org.junit.Assert.assertEquals(false, cache.get(TerminalSymbolFallback.PRIVATE_USE_BMP_START + 1));
    }
}
