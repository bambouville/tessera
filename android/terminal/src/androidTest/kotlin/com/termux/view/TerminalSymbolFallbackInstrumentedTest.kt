package com.termux.view

import android.content.ContentValues
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.provider.MediaStore
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.terminal.R
import com.termux.terminal.TerminalEmulator
import com.termux.terminal.TerminalOutput
import com.termux.terminal.TextStyle
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import kotlin.math.ceil
import kotlin.math.roundToInt

/** Native Canvas evidence without an activity, session or host. */
@RunWith(AndroidJUnit4::class)
class TerminalSymbolFallbackInstrumentedTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val primary by lazy { context.resources.getFont(R.font.ubuntu_mono) }
    private val symbols by lazy { context.resources.getFont(R.font.symbols_nerd_font_mono) }

    private data class Frame(val bitmap: Bitmap, val cell: RectF, val renderer: TerminalRenderer)

    private fun render(text: String, symbolsFace: Typeface?, rows: Int = 1, showCursor: Boolean = false, existingRenderer: TerminalRenderer? = null, textSize: Int = 64): Frame {
        // Ubuntu Mono has no PUA glyphs; the default 64 px size gives an integral cell.
        val renderer = existingRenderer ?: TerminalRenderer(textSize, primary, symbolsFace)
        val emulator = TerminalEmulator(NullOutput(), 6, rows, renderer.fontWidth.roundToInt(),
            renderer.fontLineSpacing, 100, null)
        val palette = emulator.mColors.mCurrentColors
        palette[TextStyle.COLOR_INDEX_FOREGROUND] = Color.WHITE
        palette[TextStyle.COLOR_INDEX_BACKGROUND] = Color.BLACK
        palette[0] = Color.BLACK
        palette[TextStyle.COLOR_INDEX_CURSOR] = Color.MAGENTA
        val bytes = ((if (showCursor) "\u001b[?25h" else "\u001b[?25l") + text).encodeToByteArray()
        emulator.append(bytes, bytes.size)
        val padding = 4f
        val bitmap = Bitmap.createBitmap(ceil(renderer.fontWidth * 6 + padding * 2).toInt(),
            renderer.fontLineSpacingAndAscent + renderer.fontLineSpacing * rows + padding.toInt() * 2,
            Bitmap.Config.ARGB_8888).apply { density = Bitmap.DENSITY_NONE; eraseColor(Color.BLACK) }
        val canvas = Canvas(bitmap)
        canvas.translate(padding, padding)
        renderer.render(emulator, canvas, 0, -1, -1, -1, -1)
        val top = padding + renderer.fontLineSpacingAndAscent
        return Frame(bitmap, RectF(padding, top, padding + renderer.fontWidth, top + renderer.fontLineSpacing), renderer)
    }

    @Test fun separatorsFillTheirCellsAndDoNotTouchNeighborBackgrounds() {
        for (cp in intArrayOf(0xE0B0, 0xE0B2, 0xE0B8, 0xE0CE, 0xE0C0, 0xE0C2)) {
            val prefix = "\u001b[44m\u001b[2J\u001b[2;2H\u001b[40;37m"
            val without = render(prefix + " ", symbols, rows = 3, textSize = 100)
            val frame = render(prefix + String(Character.toChars(cp)), symbols, rows = 3, textSize = 100)
            save(without.bitmap, "separator-${cp.toString(16)}-backgrounds")
            save(frame.bitmap, "separator-${cp.toString(16)}-clipped")
            val cell = RectF(frame.cell).apply { offset(width(), height()) }
            for (y in 0 until frame.bitmap.height) for (x in 0 until frame.bitmap.width) {
                if (cell.contains(x + .5f, y + .5f)) continue
                assertEquals("U+${cp.toString(16)} neighbor ($x,$y)",
                    without.bitmap.getPixel(x, y), frame.bitmap.getPixel(x, y))
            }
            val left = cell.left.toInt(); val right = cell.right.toInt() - 1
            val top = cell.top.toInt(); val bottom = cell.bottom.toInt() - 1
            fun ink(x: Int, y: Int) = Color.red(frame.bitmap.getPixel(x, y)) >= 128
            assertTrue("left edge", (top..bottom).any { ink(left, it) })
            assertTrue("right edge", (top..bottom).any { ink(right, it) })
            assertTrue("top edge", (left..right).any { ink(it, top) })
            assertTrue("bottom edge", (left..right).any { ink(it, bottom) })
        }
    }

    @Test fun ordinaryForegroundStaysAboveBarAndUnderlineCursors() {
        for ((style, character) in listOf(6 to "M", 4 to "g")) {
            for (effects in listOf("0", "1;3", "2;7", "4;9")) {
                val text = "\u001b[${effects}m$character \u001b[1;1H\u001b[$style q"
                val base = render(text, null, showCursor = true)
                val enabled = render(text, symbols, showCursor = true)
                save(base.bitmap, "ordinary-cursor-$style-${effects.replace(';', '-')}-base")
                save(enabled.bitmap, "ordinary-cursor-$style-${effects.replace(';', '-')}-symbols")
                assertTrue("$character cursor $style effects $effects must retain base foreground order",
                    base.bitmap.sameAs(enabled.bitmap))
            }
        }
    }

    @Test fun ordinaryNeighborOverhangKeepsTheBaseCursorOrder() {
        for (style in intArrayOf(4, 6)) {
            for (preceding in listOf(false, true)) {
                val text = if (preceding) "\u001b[3m_\u001b[0m \u001b[1;2H\u001b[$style q"
                    else " \u001b[3m_\u001b[0m \u001b[1;1H\u001b[$style q"
                val base = render(text, null, showCursor = true)
                val enabled = render(text, symbols, showCursor = true)
                save(base.bitmap, "neighbor-$preceding-$style-base")
                save(enabled.bitmap, "neighbor-$preceding-$style-symbols")
                assertTrue("Ordinary neighbor order must equal base", base.bitmap.sameAs(enabled.bitmap))
                assertFalse(enabled.renderer.cursorDeferredForTest())
                assertEquals(0, enabled.renderer.cursorReplayCountForTest())
            }
        }
    }

    @Test fun deferredCursorRestoresFollowingOrdinaryInkWithoutBorrowedSymbolInk() {
        for (style in intArrayOf(2, 4, 6)) {
            val text = "\uF0C8 \u001b[3m_\u001b[0m\u001b[1;2H\u001b[$style q"
            val base = render(text, null, showCursor = true)
            val enabled = render(text, symbols, showCursor = true)
            save(base.bitmap, "mixed-neighbor-$style-base")
            save(enabled.bitmap, "mixed-neighbor-$style-symbols")
            assertTrue(enabled.renderer.cursorDeferredForTest())
            assertEquals(0, enabled.renderer.cursorReplayCountForTest())
            val rect = RectF(enabled.cell).apply {
                offset(width(), 0f)
                if (style == 4) top = bottom - height() / 4f
                if (style == 6) right = left + width() / 4f
            }
            for (y in rect.top.toInt() until rect.bottom.toInt()) for (x in rect.left.toInt() until rect.right.toInt()) {
                assertEquals("Ordinary ink above cursor $style at $x,$y", base.bitmap.getPixel(x, y), enabled.bitmap.getPixel(x, y))
            }
        }
    }

    @Test fun cursorDefersOnlyForAnInteractingFallbackSymbol() {
        val cases = listOf(
            "M g\u001b[1;2H" to false,
            "\uF09B  X\u001b[1;4H" to false,
            "\uE0B0 \u001b[1;2H" to false,
            "\uF09BX\u001b[1;2H" to false,
            "\uF09B\u0301 \u001b[1;1H" to false,
            "\uF0C8 \u001b[1;1H" to true,
            "\uF0C8 \u001b[1;2H" to true,
        )
        for ((text, expected) in cases) {
            val frame = render(text + "\u001b[4 q", symbols, showCursor = true)
            assertEquals(text, expected, frame.renderer.cursorDeferredForTest())
            if (!expected) assertEquals(0, frame.renderer.cursorReplayCountForTest())
        }
        val first = render("\uF0C8 \u001b[1;2H", symbols, showCursor = true)
        assertTrue(first.renderer.cursorDeferredForTest())
        val ordinary = render("ABC", symbols, showCursor = true, existingRenderer = first.renderer)
        assertFalse(ordinary.renderer.cursorDeferredForTest())
        assertEquals(0, ordinary.renderer.cursorReplayCountForTest())
        val hidden = render("\uF0C8 \u001b[1;2H", symbols, existingRenderer = first.renderer)
        assertFalse(hidden.renderer.cursorDeferredForTest())
        assertEquals(0, hidden.renderer.cursorReplayCountForTest())
    }

    @Test fun aBorrowedBlankNeverCoversAnyCursorStyle() {
        for (style in intArrayOf(2, 4, 6)) {
            val cursor = "\u001b[1;2H\u001b[$style q"
            val frame = render("\uF0C8 " + cursor, symbols, showCursor = true)
            val control = render("  " + cursor, symbols, showCursor = true)
            val hidden = render("\uF0C8 " + cursor, symbols)
            save(frame.bitmap, "borrowed-cursor-$style")
            val cell = RectF(frame.cell).apply { offset(width(), 0f) }
            val cursorRect = RectF(cell).apply {
                if (style == 4) top = bottom - height() / 4f
                if (style == 6) right = left + width() / 4f
            }
            for (y in 0 until frame.bitmap.height) for (x in 0 until frame.bitmap.width) {
                if (cursorRect.contains(x + .5f, y + .5f)) {
                    assertEquals("cursor $style ($x,$y)", control.bitmap.getPixel(x, y), frame.bitmap.getPixel(x, y))
                } else {
                    assertEquals("outside cursor $style ($x,$y)", hidden.bitmap.getPixel(x, y), frame.bitmap.getPixel(x, y))
                }
            }
        }
    }

    @Test fun aBlockCursorDoesNotInvertTheBorrowedPartOfItsOwnIcon() {
        val text = "\uF0C8 \u001b[1;1H\u001b[2 q"
        val shown = render(text, symbols, showCursor = true)
        val hidden = render(text, symbols)
        save(shown.bitmap, "own-icon-block-cursor")
        assertEquals(1, shown.renderer.cursorReplayCountForTest())
        for (y in 0 until shown.bitmap.height) for (x in 0 until shown.bitmap.width) {
            if (shown.cell.contains(x + .5f, y + .5f)) continue
            assertEquals("outside block ($x,$y)", hidden.bitmap.getPixel(x, y), shown.bitmap.getPixel(x, y))
        }
        // An ordinary block cursor must retain Termux's existing inversion.
        val ordinary = "A \u001b[1;1H\u001b[2 q"
        assertTrue(render(ordinary, null, showCursor = true).bitmap.sameAs(
            render(ordinary, symbols, showCursor = true).bitmap))
    }

    @Test fun followingOrdinaryInkStaysAboveBorrowedSymbolsWithHiddenCursor() {
        val blue = "\u001b[38;2;0;0;255m\uF0C8 "
        val yellow = "\u001b[38;2;255;255;0;3m_\u001b[0m"
        val icon = render(blue, symbols)
        val actual = render(blue + yellow, symbols)
        val expected = icon.bitmap.copy(Bitmap.Config.ARGB_8888, true)
        val paint = Paint().apply {
            typeface = primary
            textSize = 64f
            isAntiAlias = true
            textSkewX = -.35f
            color = Color.YELLOW
        }
        val x = icon.cell.left + 2 * icon.cell.width()
        val baseline = icon.cell.bottom - icon.renderer.fontLineSpacingAndAscent
        Canvas(expected).drawTextRun(charArrayOf('_'), 0, 1, 0, 1, x, baseline, false, paint)
        save(expected, "hidden-order-expected")
        save(actual.bitmap, "hidden-order-actual")
        var overlap = 0
        for (y in 0 until expected.height) for (px in 0 until expected.width) {
            if (Color.blue(icon.bitmap.getPixel(px, y)) > 0 && Color.red(expected.getPixel(px, y)) > 0) overlap++
        }
        assertTrue("The fixture must contain ordinary ink above blue symbol ink", overlap > 0)
        assertTrue("Following ordinary foreground must be above the symbol", expected.sameAs(actual.bitmap))
        assertFalse(actual.renderer.cursorDeferredForTest())
        assertEquals(0, actual.renderer.cursorReplayCountForTest())
    }

    @Test fun interactingCursorDoesNotReplayDistantOrdinaryRows() {
        val text = "\uF0C8 " + (2..30).joinToString("") { row -> "\u001b[$row;1Hplain" } + "\u001b[1;2H\u001b[4 q"
        val small = render("\uF0C8 \u001b[1;2H\u001b[4 q", symbols, showCursor = true)
        val tall = render(text, symbols, rows = 30, showCursor = true)
        assertTrue(tall.renderer.cursorDeferredForTest())
        assertEquals(0, tall.renderer.cursorReplayCountForTest())
        assertEquals("Only the symbol-bearing row needs an ordered foreground pass",
            small.renderer.foregroundPassCountForTest(), tall.renderer.foregroundPassCountForTest())
        save(tall.bitmap, "distant-rows-no-replay")
    }

    @Test fun overhangingIconInkFitsOneCellOrAFollowingBlank() {
        for (blank in listOf(false, true)) {
            // The black X occupies the next cell without adding visible foreground ink.
            val frame = render("\uEE04" + if (blank) " " else "\u001b[30mX", symbols)
            save(frame.bitmap, if (blank) "icon-ee04-blank" else "icon-ee04-occupied")
            // White on black, so a channel is the pixel's coverage. The icon
            // is placed at a fraction of a pixel; an edge column covered by
            // less than half a pixel is antialiasing, not ink in the neighbour.
            val ink = inkBounds(frame.bitmap, minimum = 128)
            val right = frame.cell.left + frame.cell.width() * if (blank) 2 else 1
            assertTrue("left ink: $ink vs ${frame.cell}", ink.left >= frame.cell.left)
            assertTrue("right ink: $ink vs $right", ink.right <= right)
            if (blank) assertTrue("The blank must allow the icon to grow", ink.width() > frame.cell.width())
        }
    }

    @Test fun multiScalarCellsDrawExactlyAsWithNoSymbolsFace() {
        for ((name, suffix) in listOf("mark" to "\u0301", "joiner" to "\u200D", "variation" to "\uFE0F")) {
            val text = "\uF09B$suffix X"
            val enabled = render(text, symbols)
            val disabled = render(text, null)
            save(enabled.bitmap, "multi-$name-enabled")
            save(disabled.bitmap, "multi-$name-disabled")
            assertTrue("$name must keep the original font chain", enabled.bitmap.sameAs(disabled.bitmap))
        }
    }

    @Test fun aNullSymbolsFaceStillDrawsTheTerminal() {
        val frame = render("A\uE0B0\uF09B", null)
        save(frame.bitmap, "null-symbols")
        assertFalse(inkBounds(frame.bitmap).isEmpty)
    }

    @Test fun symbolProbeCacheIsBoundedAcrossPositiveAndNegativeAnswers() {
        val renderer = TerminalRenderer(64, primary, symbols)
        for (cp in 0xE000 until 0xE000 + TerminalSymbolFallback.SYMBOL_CACHE_CAPACITY * 3) {
            renderer.probeSymbolForTest(cp)
            assertTrue(renderer.symbolCacheSizeForTest() <= TerminalSymbolFallback.SYMBOL_CACHE_CAPACITY)
        }
        assertTrue(renderer.probeSymbolForTest(0xF09B))
        assertFalse(renderer.probeSymbolForTest(0xF8FF))
    }

    private fun inkBounds(bitmap: Bitmap, minimum: Int = 1): RectF {
        var left = bitmap.width
        var top = bitmap.height
        var right = -1
        var bottom = -1
        for (y in 0 until bitmap.height) for (x in 0 until bitmap.width) {
            val color = bitmap.getPixel(x, y)
            if (maxOf(Color.red(color), Color.green(color), Color.blue(color)) >= minimum) {
                left = minOf(left, x); top = minOf(top, y)
                right = maxOf(right, x); bottom = maxOf(bottom, y)
            }
        }
        assertTrue("Expected foreground ink", right >= left && bottom >= top)
        return RectF(left.toFloat(), top.toFloat(), (right + 1).toFloat(), (bottom + 1).toFloat())
    }

    private fun save(bitmap: Bitmap, name: String) {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, "$name.png")
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
            put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/tessera-symbols")
        }
        val resolver = context.contentResolver
        val uri = checkNotNull(resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
        checkNotNull(resolver.openOutputStream(uri)).use {
            assertTrue(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
    }

    private class NullOutput : TerminalOutput() {
        override fun write(data: ByteArray, offset: Int, count: Int) {}
        override fun titleChanged(oldTitle: String?, newTitle: String?) {}
        override fun hostDirectoryChanged(uri: String?) {}
        override fun onCopyTextToClipboard(text: String?) {}
        override fun onPasteTextFromClipboard() {}
        override fun onBell() {}
        override fun onColorsChanged() {}
    }
}
