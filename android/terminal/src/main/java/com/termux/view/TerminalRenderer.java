package com.termux.view;

import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.graphics.PorterDuff;
import android.graphics.Typeface;
import android.graphics.fonts.Font;
import android.graphics.text.PositionedGlyphs;
import android.graphics.text.TextRunShaper;

import com.termux.terminal.TerminalBuffer;
import com.termux.terminal.TerminalEmulator;
import com.termux.terminal.TerminalRow;
import com.termux.terminal.TextPresentation;
import com.termux.terminal.TextStyle;
import com.termux.terminal.WcWidth;

/**
 * Renderer of a {@link TerminalEmulator} into a {@link Canvas}.
 * <p/>
 * Saves font metrics, so needs to be recreated each time the typeface or font size changes.
 */
public final class TerminalRenderer {

    final int mTextSize;
    final Typeface mTypeface;
    private final Paint mTextPaint = new Paint();
    private final Paint mSymbolsPaint = new Paint();
    private final Paint mCoveragePaint = new Paint();
    private final Font mSelectedFont;
    private final Font mSymbolsFont;
    private final float mSymbolsAscent;
    private final float mSymbolsDescent;
    private final TerminalSymbolCache<SymbolMetrics> mSymbolMetrics = new TerminalSymbolCache<>();
    private final Path mSymbolPath = new Path();
    private final RectF mSymbolBounds = new RectF();

    private static final class DeferredRun {
        int column, columns, index, length;
        float advance;
        long style;
        boolean reverse, cursor, nextBlank;
        SymbolMetrics symbol;
    }
    private DeferredRun[] mDeferredRuns = new DeferredRun[0];
    private int mDeferredRunCount;
    private int mForegroundPassCount;
    private int mCursorReplayCount;
    private boolean mCursorDeferred;
    boolean cursorDeferredForTest() { return mCursorDeferred; }
    int cursorReplayCountForTest() { return mCursorReplayCount; }
    int foregroundPassCountForTest() { return mForegroundPassCount; }

    private void paintOrDeferRun(Canvas canvas, char[] text, int[] palette, float y, int column, int columns,
                                 int index, int length, float advance, long style, boolean reverse,
                                 boolean cursor, int cursorShape, SymbolMetrics symbol, boolean nextBlank,
                                 boolean deferForeground) {
        final int color = cursor ? palette[TextStyle.COLOR_INDEX_CURSOR] : 0;
        final boolean inverted = cursor && cursorShape == TerminalEmulator.TERMINAL_CURSOR_STYLE_BLOCK;
        drawTextRun(canvas, text, palette, y, column, columns, index, length, advance,
            deferForeground ? 0 : color, cursorShape, style, reverse || inverted,
            symbol != null, false, false, symbol, false, deferForeground);
        if (!deferForeground) return;
        if (mDeferredRunCount == mDeferredRuns.length) {
            mDeferredRuns = java.util.Arrays.copyOf(mDeferredRuns, Math.max(8, mDeferredRunCount * 2));
        }
        DeferredRun run = mDeferredRuns[mDeferredRunCount];
        if (run == null) mDeferredRuns[mDeferredRunCount] = run = new DeferredRun();
        run.column = column; run.columns = columns; run.index = index; run.length = length;
        run.advance = advance; run.style = style; run.reverse = reverse; run.cursor = cursor;
        run.symbol = symbol; run.nextBlank = nextBlank;
        mDeferredRunCount++;
    }

    private void paintDeferredForeground(Canvas canvas, char[] text, int[] palette, float y, int cursorShape) {
        for (int i = 0; i < mDeferredRunCount; i++) {
            DeferredRun run = mDeferredRuns[i];
            final int cursor = run.cursor ? palette[TextStyle.COLOR_INDEX_CURSOR] : 0;
            final boolean block = run.cursor && cursorShape == TerminalEmulator.TERMINAL_CURSOR_STYLE_BLOCK;
            if (run.symbol == null) {
                drawTextRun(canvas, text, palette, y, run.column, run.columns, run.index, run.length, run.advance,
                    cursor, cursorShape, run.style, run.reverse || block, false, false, false, null, true, false);
            } else {
                // A block inverts only its own cell, never the borrowed part of an icon.
                if (run.cursor && !block) paintSymbolCursor(canvas, palette, y, run, cursorShape);
                drawTextRun(canvas, text, palette, y, run.column, run.columns, run.index, run.length, run.advance,
                    0, cursorShape, run.style, run.reverse, true, true, run.nextBlank, run.symbol, true, false);
                if (block) {
                    paintSymbolCursor(canvas, palette, y, run, cursorShape);
                    canvas.save();
                    canvas.clipRect(run.column * mFontWidth, y - mFontLineSpacing,
                        (run.column + run.columns) * mFontWidth, y);
                    drawTextRun(canvas, text, palette, y, run.column, run.columns, run.index, run.length, run.advance,
                        0, cursorShape, run.style, true, true, true, run.nextBlank, run.symbol, true, false);
                    canvas.restore();
                    mCursorReplayCount++;
                }
            }
            run.symbol = null;
            mForegroundPassCount++;
        }
    }

    private void paintSymbolCursor(Canvas canvas, int[] palette, float y, DeferredRun run, int style) {
        float left = run.column * mFontWidth;
        float right = left + run.columns * mFontWidth;
        float height = mFontLineSpacing;
        if (style == TerminalEmulator.TERMINAL_CURSOR_STYLE_UNDERLINE) height /= 4.f;
        else if (style == TerminalEmulator.TERMINAL_CURSOR_STYLE_BAR) right = left + (right - left) / 4.f;
        mTextPaint.setColor(palette[TextStyle.COLOR_INDEX_CURSOR]);
        canvas.drawRect(left, y - height, right, y, mTextPaint);
    }

    private static final class SymbolMetrics {
        final float advance, minX, minY, maxX, maxY;
        SymbolMetrics(float advance, float minX, float minY, float maxX, float maxY) {
            this.advance = advance;
            this.minX = minX; this.minY = minY; this.maxX = maxX; this.maxY = maxY;
        }
    }
    private static final SymbolMetrics MISSING_SYMBOL = new SymbolMetrics(0, 0, 0, 0, 0);

    /** The width of a single mono spaced character obtained by {@link Paint#measureText(String)} on a single 'X'. */
    final float mFontWidth;
    /** The {@link Paint#getFontSpacing()}. See http://www.fampennings.nl/maarten/android/08numgrid/font.png */
    final int mFontLineSpacing;
    /** The {@link Paint#ascent()}. See http://www.fampennings.nl/maarten/android/08numgrid/font.png */
    private final int mFontAscent;
    /** The {@link #mFontLineSpacing} + {@link #mFontAscent}. */
    final int mFontLineSpacingAndAscent;

    private final float[] asciiMeasures = new float[127];

    /**
     * Resolved {@link TextPresentation} table: the character actually drawn for
     * each candidate code point, which is the candidate itself whenever this
     * typeface chain already renders it as a text glyph of the right width.
     */
    private final char[] textPresentation = new char[TextPresentation.count()];
    /** Reusable substituted copy of the row being drawn. See {@link #presentationRow(char[])}. */
    private char[] presentationRowBuffer = new char[0];

    /** A null symbolsTypeface preserves the original terminal font chain. */
    public TerminalRenderer(int textSize, Typeface typeface, Typeface symbolsTypeface) {
        mTextSize = textSize;
        mTypeface = typeface;

        mTextPaint.setTypeface(typeface);
        mTextPaint.setAntiAlias(true);
        mTextPaint.setTextSize(textSize);
        mCoveragePaint.set(mTextPaint);
        mSymbolsPaint.set(mTextPaint);
        if (symbolsTypeface != null) {
            mSymbolsPaint.setTypeface(symbolsTypeface);
            mSymbolsPaint.setHinting(Paint.HINTING_OFF);
            mSymbolsPaint.setSubpixelText(true);
            mSelectedFont = TextRunShaper.shapeTextRun("X", 0, 1, 0, 1, 0, 0, false, mCoveragePaint).getFont(0);
            // The symbols face has no ASCII; identify it with one of its icons.
            mSymbolsFont = TextRunShaper.shapeTextRun("\uf09b", 0, 1, 0, 1, 0, 0, false, mSymbolsPaint).getFont(0);
            Paint.FontMetrics metrics = new Paint.FontMetrics();
            mSymbolsFont.getMetrics(mSymbolsPaint, metrics);
            mSymbolsAscent = -metrics.ascent;
            mSymbolsDescent = metrics.descent;
        } else {
            mSelectedFont = null;
            mSymbolsFont = null;
            mSymbolsAscent = mSymbolsDescent = 0;
        }

        mFontLineSpacing = (int) Math.ceil(mTextPaint.getFontSpacing());
        mFontAscent = (int) Math.ceil(mTextPaint.ascent());
        mFontLineSpacingAndAscent = mFontLineSpacing + mFontAscent;
        mFontWidth = mTextPaint.measureText("X");

        StringBuilder sb = new StringBuilder(" ");
        for (int i = 0; i < asciiMeasures.length; i++) {
            sb.setCharAt(0, (char) i);
            asciiMeasures[i] = mTextPaint.measureText(sb, 0, 1);
        }

        // Decide the text-presentation substitutions by measuring this font
        // chain rather than by assuming what it covers: a candidate is replaced
        // only when this chain cannot draw it as a one-cell text glyph and can
        // draw its twin. On a device whose fonts do cover it, nothing changes.
        for (int i = 0; i < textPresentation.length; i++) {
            char source = TextPresentation.source(i);
            char substitute = TextPresentation.substitute(i);
            textPresentation[i] = (!fitsItsCell(source) && fitsItsCell(substitute)) ? substitute : source;
        }
    }

    /** Allocates and probes once per distinct PUA scalar, never once per cell per frame. */
    private SymbolMetrics symbolMetrics(int codePoint, int scalarCount) {
        if (mSymbolsFont == null || !TerminalSymbolFallback.shouldSubstitute(codePoint, scalarCount, false, true)) return null;
        SymbolMetrics metrics = mSymbolMetrics.get(codePoint);
        if (metrics == null) {
            String text = new String(Character.toChars(codePoint));
            boolean ownFaceHasGlyph = hasOwnGlyph(mCoveragePaint, mSelectedFont, text);
            boolean useSymbols = TerminalSymbolFallback.shouldSubstitute(codePoint, scalarCount, ownFaceHasGlyph,
                !ownFaceHasGlyph && hasOwnGlyph(mSymbolsPaint, mSymbolsFont, text));
            if (useSymbols) {
                mSymbolPath.reset();
                mSymbolsPaint.getTextPath(text, 0, text.length(), 0, 0, mSymbolPath);
                // computeBounds includes off-curve controls. Approximate only on
                // a cold probe, tightly enough to stay far below the half-pixel bleed.
                float[] outline = mSymbolPath.approximate(0.001f);
                mSymbolBounds.setEmpty();
                for (int i = 0; i + 2 < outline.length; i += 3) {
                    float x = outline[i + 1], y = outline[i + 2];
                    if (i == 0) mSymbolBounds.set(x, y, x, y);
                    else {
                        mSymbolBounds.left = Math.min(mSymbolBounds.left, x);
                        mSymbolBounds.top = Math.min(mSymbolBounds.top, y);
                        mSymbolBounds.right = Math.max(mSymbolBounds.right, x);
                        mSymbolBounds.bottom = Math.max(mSymbolBounds.bottom, y);
                    }
                }
                // Paint paths use y down; the shared geometry uses y up from the baseline.
                metrics = new SymbolMetrics(mSymbolsPaint.measureText(text), mSymbolBounds.left, -mSymbolBounds.bottom,
                    mSymbolBounds.right, -mSymbolBounds.top);
            } else { metrics = MISSING_SYMBOL; }
            mSymbolMetrics.put(codePoint, metrics);
        }
        return metrics.advance > 0 ? metrics : null;
    }

    int symbolCacheSizeForTest() { return mSymbolMetrics.size(); }
    boolean probeSymbolForTest(int codePoint) { return symbolMetrics(codePoint, 1) != null; }

    private static boolean hasOwnGlyph(Paint paint, Font primary, String text) {
        PositionedGlyphs glyphs = TextRunShaper.shapeTextRun(text, 0, text.length(), 0, text.length(), 0, 0, false, paint);
        return glyphs.glyphCount() == 1 && glyphs.getGlyphId(0) != 0 && primary.equals(glyphs.getFont(0));
    }

    /**
     * True when this font chain draws {@code c} as a glyph that occupies exactly
     * the cells {@link WcWidth} reserves for it. False both for a code point no
     * installed face covers (drawn as .notdef) and for one the colour emoji face
     * claims (drawn at emoji width and then squeezed by {@link #drawTextRun}).
     */
    private boolean fitsItsCell(char c) {
        String text = String.valueOf(c);
        if (!mTextPaint.hasGlyph(text)) return false;
        return Math.abs(mTextPaint.measureText(text) / mFontWidth - WcWidth.width(c)) <= 0.01f;
    }

    /**
     * The character this renderer draws for {@code c}: {@code c} itself unless it
     * is a {@link TextPresentation} candidate this font chain cannot draw as a
     * one-cell text glyph, in which case its text twin. Public so tests can ask
     * which way the measurement went on the device they run on.
     */
    public char presentationOf(char c) {
        final int index = TextPresentation.indexOf(c);
        return index < 0 ? c : textPresentation[index];
    }

    /** True when this font chain has a real glyph for {@code c} rather than .notdef. */
    public boolean hasGlyph(char c) {
        return mTextPaint.hasGlyph(String.valueOf(c));
    }

    /**
     * The row's characters with every substituted candidate replaced by its text
     * twin. Returns the row's own array when there is nothing to replace, so an
     * ASCII row costs one scan and no copy, and never mutates the row itself —
     * the emulator keeps the code points the host sent.
     */
    private char[] presentationRow(char[] text) {
        int first = -1;
        for (int i = 0; i < text.length; i++) {
            if (presentationOf(text[i]) != text[i]) {
                first = i;
                break;
            }
        }
        if (first < 0) return text;
        if (presentationRowBuffer.length < text.length) presentationRowBuffer = new char[text.length];
        System.arraycopy(text, 0, presentationRowBuffer, 0, text.length);
        for (int i = first; i < text.length; i++) presentationRowBuffer[i] = presentationOf(presentationRowBuffer[i]);
        return presentationRowBuffer;
    }

    private static boolean isBlankCell(char[] text, int index, int used) {
        if (index >= used) return true;
        if (text[index] != 0 && text[index] != ' ') return false;
        // A space with an attached mark is visible, just like a SwiftTerm grapheme cell.
        return index + 1 >= used || WcWidth.width(text, index + 1) > 0;
    }

    /** Render the terminal to a canvas with at a specified row scroll, and an optional rectangular selection. */
    public final void render(TerminalEmulator mEmulator, Canvas canvas, int topRow,
                             int selectionY1, int selectionY2, int selectionX1, int selectionX2) {
        render(mEmulator, canvas, topRow, 0, selectionY1, selectionY2, selectionX1, selectionX2);
    }

    /** Draw the partial first and last rows at the continuous viewport offset. */
    public final void render(TerminalEmulator mEmulator, Canvas canvas, int topRow, float offsetPixels,
                             int selectionY1, int selectionY2, int selectionX1, int selectionX2) {
        final boolean reverseVideo = mEmulator.isReverseVideo();
        final int endRow = Math.min(mEmulator.mRows,
            topRow + mEmulator.mRows + (offsetPixels > 0 ? 1 : 0));
        final int columns = mEmulator.mColumns;
        final int cursorCol = mEmulator.getCursorCol();
        final int cursorRow = mEmulator.getCursorRow();
        final boolean cursorVisible = mEmulator.shouldCursorBeVisible();
        final TerminalBuffer screen = mEmulator.getScreen();
        final int[] palette = mEmulator.mColors.mCurrentColors;
        final int cursorShape = mEmulator.getCursorStyle();

        if (reverseVideo)
            canvas.drawColor(palette[TextStyle.COLOR_INDEX_FOREGROUND], PorterDuff.Mode.SRC);

        mCursorDeferred = false;
        mCursorReplayCount = 0;
        mForegroundPassCount = 0;
        float heightOffset = mFontLineSpacingAndAscent - offsetPixels;
        for (int row = topRow; row < endRow; row++) {
            heightOffset += mFontLineSpacing;

            final int cursorX = (row == cursorRow && cursorVisible) ? cursorCol : -1;
            int selx1 = -1, selx2 = -1;
            if (row >= selectionY1 && row <= selectionY2) {
                if (row == selectionY1) selx1 = selectionX1;
                selx2 = (row == selectionY2) ? selectionX2 : mEmulator.mColumns;
            }

            TerminalRow lineObject = screen.allocateFullLineIfNecessary(screen.externalToInternalRow(row));
            final char[] line = presentationRow(lineObject.mText);
            final int charsUsedInLine = lineObject.getSpaceUsed();

            mDeferredRunCount = 0;
            boolean deferForeground = false;
            int previousSymbolColumn = -2, previousSymbolCodePoint = 0;
            SymbolMetrics previousSymbol = null;
            long lastRunStyle = 0;
            boolean lastRunInsideCursor = false;
            boolean lastRunInsideSelection = false;
            int lastRunStartColumn = -1;
            int lastRunStartIndex = 0;
            boolean lastRunFontWidthMismatch = false;
            SymbolMetrics lastRunSymbol = null;
            int currentCharIndex = 0;
            float measuredWidthForRun = 0.f;

            for (int column = 0; column < columns; ) {
                final char charAtIndex = line[currentCharIndex];
                final boolean charIsHighsurrogate = Character.isHighSurrogate(charAtIndex);
                final int charsForCodePoint = charIsHighsurrogate ? 2 : 1;
                final int codePoint = charIsHighsurrogate ? Character.toCodePoint(charAtIndex, line[currentCharIndex + 1]) : charAtIndex;
                final int codePointWcWidth = WcWidth.width(codePoint);
                final boolean insideCursor = (cursorX == column || (codePointWcWidth == 2 && cursorX == column + 1));
                final boolean insideSelection = column >= selx1 && column <= selx2;
                final long style = lineObject.getStyle(column);

                // Check if the measured text width for this code point is not the same as that expected by wcwidth().
                // This could happen for some fonts which are not truly monospace, or for more exotic characters such as
                // smileys which android font renders as wide.
                // If this is detected, we draw this code point scaled to match what wcwidth() expects.
                int scalarCount = 1;
                final boolean privateUse = mSymbolsFont != null && TerminalSymbolFallback.isPrivateUse(codePoint);
                if (privateUse) {
                    int end = currentCharIndex + charsForCodePoint;
                    while (end < charsUsedInLine && WcWidth.width(line, end) <= 0) {
                        scalarCount++;
                        end += Character.isHighSurrogate(line[end]) ? 2 : 1;
                    }
                }
                final SymbolMetrics symbol = privateUse ? symbolMetrics(codePoint, scalarCount) : null;
                final boolean usesSymbols = symbol != null;
                final float symbolsWidth = usesSymbols ? symbol.advance : 0;
                final float measuredCodePointWidth = usesSymbols ? symbolsWidth
                    : (codePoint < asciiMeasures.length) ? asciiMeasures[codePoint] : mTextPaint.measureText(line,
                        currentCharIndex, charsForCodePoint);
                final boolean fontWidthMismatch = Math.abs(measuredCodePointWidth / mFontWidth - codePointWcWidth) > 0.01;

                if (insideCursor && mSymbolsFont != null) {
                    boolean interacts = usesSymbols;
                    if (!interacts && previousSymbol != null && previousSymbolColumn + WcWidth.width(previousSymbolCodePoint) == column
                        && isBlankCell(line, currentCharIndex, charsUsedInLine)
                        && !TerminalSymbolFallback.isSeparator(previousSymbolCodePoint)
                        && (TextStyle.decodeEffect(lineObject.getStyle(previousSymbolColumn)) & TextStyle.CHARACTER_ATTRIBUTE_INVISIBLE) == 0) {
                        final double bleed = TerminalSymbolFallback.SEPARATOR_BLEED_DEVICE_PIXELS;
                        final double fit = TerminalSymbolFallback.scaleX(previousSymbolCodePoint, 1, true, true,
                            mFontWidth, previousSymbol.advance, previousSymbol.minX, previousSymbol.minY,
                            previousSymbol.maxX, previousSymbol.maxY, bleed);
                        final double origin = TerminalSymbolFallback.offsetX(previousSymbolCodePoint, fit,
                            previousSymbol.minX, previousSymbol.minY, previousSymbol.maxX, previousSymbol.maxY, bleed);
                        interacts = origin + previousSymbol.maxX * fit > mFontWidth;
                    }
                    mCursorDeferred = interacts;
                }

                if (style != lastRunStyle || insideCursor != lastRunInsideCursor || insideSelection != lastRunInsideSelection || fontWidthMismatch || lastRunFontWidthMismatch || usesSymbols || lastRunSymbol != null) {
                    if (column == 0) {
                        // Skip first column as there is nothing to draw, just record the current style.
                    } else {
                        final int columnWidthSinceLastRun = column - lastRunStartColumn;
                        final int charsSinceLastRun = currentCharIndex - lastRunStartIndex;
                        paintOrDeferRun(canvas, line, palette, heightOffset, lastRunStartColumn, columnWidthSinceLastRun,
                            lastRunStartIndex, charsSinceLastRun, measuredWidthForRun, lastRunStyle,
                            reverseVideo || lastRunInsideSelection, lastRunInsideCursor, cursorShape, lastRunSymbol,
                            column < columns && isBlankCell(line, currentCharIndex, charsUsedInLine), deferForeground);
                    }
                    measuredWidthForRun = 0.f;
                    lastRunStyle = style;
                    lastRunInsideCursor = insideCursor;
                    lastRunInsideSelection = insideSelection;
                    lastRunStartColumn = column;
                    lastRunStartIndex = currentCharIndex;
                    lastRunFontWidthMismatch = fontWidthMismatch;
                    lastRunSymbol = symbol;
                    // Earlier ordinary runs keep their base path. From the first
                    // symbol onward, finish backgrounds before ordered foregrounds.
                    if (usesSymbols) deferForeground = true;
                }
                measuredWidthForRun += measuredCodePointWidth;
                final int symbolColumn = column;
                column += codePointWcWidth;
                currentCharIndex += charsForCodePoint;
                while (currentCharIndex < charsUsedInLine && WcWidth.width(line, currentCharIndex) <= 0) {
                    // Eat combining chars so that they are treated as part of the last non-combining code point,
                    // instead of e.g. being considered inside the cursor in the next run.
                    currentCharIndex += Character.isHighSurrogate(line[currentCharIndex]) ? 2 : 1;
                }
                if (usesSymbols) {
                    previousSymbolColumn = symbolColumn;
                    previousSymbolCodePoint = codePoint;
                    previousSymbol = symbol;
                }
            }

            final int columnWidthSinceLastRun = columns - lastRunStartColumn;
            final int charsSinceLastRun = currentCharIndex - lastRunStartIndex;
            paintOrDeferRun(canvas, line, palette, heightOffset, lastRunStartColumn, columnWidthSinceLastRun,
                lastRunStartIndex, charsSinceLastRun, measuredWidthForRun, lastRunStyle,
                reverseVideo || lastRunInsideSelection, lastRunInsideCursor, cursorShape, lastRunSymbol, false, deferForeground);
            if (deferForeground) paintDeferredForeground(canvas, line, palette, heightOffset, cursorShape);
        }
    }

    private void drawTextRun(Canvas canvas, char[] text, int[] palette, float y, int startColumn, int runWidthColumns,
                             int startCharIndex, int runWidthChars, float mes, int cursor, int cursorStyle,
                             long textStyle, boolean reverseVideo, boolean usesSymbols, boolean symbolsOnly, boolean nextBlank, SymbolMetrics symbol, boolean foregroundOnly, boolean backgroundOnly) {
        int foreColor = TextStyle.decodeForeColor(textStyle);
        final int effect = TextStyle.decodeEffect(textStyle);
        int backColor = TextStyle.decodeBackColor(textStyle);
        final boolean bold = (effect & (TextStyle.CHARACTER_ATTRIBUTE_BOLD | TextStyle.CHARACTER_ATTRIBUTE_BLINK)) != 0;
        final boolean underline = (effect & TextStyle.CHARACTER_ATTRIBUTE_UNDERLINE) != 0;
        final boolean italic = (effect & TextStyle.CHARACTER_ATTRIBUTE_ITALIC) != 0;
        final boolean strikeThrough = (effect & TextStyle.CHARACTER_ATTRIBUTE_STRIKETHROUGH) != 0;
        final boolean dim = (effect & TextStyle.CHARACTER_ATTRIBUTE_DIM) != 0;

        if ((foreColor & 0xff000000) != 0xff000000) {
            // Let bold have bright colors if applicable (one of the first 8):
            if (bold && foreColor >= 0 && foreColor < 8) foreColor += 8;
            foreColor = palette[foreColor];
        }

        if ((backColor & 0xff000000) != 0xff000000) {
            backColor = palette[backColor];
        }

        // Reverse video here if _one and only one_ of the reverse flags are set:
        final boolean reverseVideoHere = reverseVideo ^ (effect & (TextStyle.CHARACTER_ATTRIBUTE_INVERSE)) != 0;
        if (reverseVideoHere) {
            int tmp = foreColor;
            foreColor = backColor;
            backColor = tmp;
        }

        float left = startColumn * mFontWidth;
        float right = left + runWidthColumns * mFontWidth;

        final float naturalAdvance = mes;
        mes = mes / mFontWidth;
        float scaleX = 1.f, scaleY = 1.f, translateX = 0.f, translateY = 0.f;
        final boolean savedMatrix = symbolsOnly || (!usesSymbols && Math.abs(mes - runWidthColumns) > 0.01);
        if (symbolsOnly) {
            final int codePoint = Character.codePointAt(text, startCharIndex, startCharIndex + runWidthChars);
            final double bleed = TerminalSymbolFallback.SEPARATOR_BLEED_DEVICE_PIXELS;
            scaleX = (float) TerminalSymbolFallback.scaleX(codePoint, runWidthColumns, true,
                nextBlank, mFontWidth, naturalAdvance, symbol.minX, symbol.minY, symbol.maxX, symbol.maxY, bleed);
            scaleY = (float) TerminalSymbolFallback.scaleY(codePoint, scaleX, mFontLineSpacing,
                mSymbolsAscent, mSymbolsDescent, symbol.minX, symbol.minY, symbol.maxX, symbol.maxY, bleed);
            final float baseline = (float) TerminalSymbolFallback.baseline(codePoint, scaleY, mFontLineSpacing,
                mSymbolsAscent, mSymbolsDescent, symbol.minX, symbol.minY, symbol.maxX, symbol.maxY, bleed);
            translateX = left + (float) TerminalSymbolFallback.offsetX(codePoint, scaleX,
                symbol.minX, symbol.minY, symbol.maxX, symbol.maxY, bleed);
            translateY = y - baseline;
        } else if (savedMatrix) {
            scaleX = runWidthColumns / mes;
            left *= mes / runWidthColumns;
            right *= mes / runWidthColumns;
        }
        if (savedMatrix) {
            canvas.save();
            if (symbolsOnly && TerminalSymbolFallback.isSeparator(Character.codePointAt(text, startCharIndex, startCharIndex + runWidthChars))) {
                canvas.clipRect(left, y - mFontLineSpacing, right, y);
            }
            canvas.translate(translateX, translateY);
            canvas.scale(scaleX, scaleY);
        }

        if (!symbolsOnly && !foregroundOnly && backColor != palette[TextStyle.COLOR_INDEX_BACKGROUND]) {
            // Only draw non-default background.
            mTextPaint.setColor(backColor);
            canvas.drawRect(left, y - mFontLineSpacingAndAscent + mFontAscent, right, y, mTextPaint);
        }

        if (!symbolsOnly && cursor != 0) {
            mTextPaint.setColor(cursor);
            float cursorHeight = mFontLineSpacingAndAscent - mFontAscent;
            if (cursorStyle == TerminalEmulator.TERMINAL_CURSOR_STYLE_UNDERLINE) cursorHeight /= 4.;
            else if (cursorStyle == TerminalEmulator.TERMINAL_CURSOR_STYLE_BAR) right -= ((right - left) * 3) / 4.;
            canvas.drawRect(left, y - cursorHeight, right, y, mTextPaint);
        }

        if ((!usesSymbols || symbolsOnly) && (effect & TextStyle.CHARACTER_ATTRIBUTE_INVISIBLE) == 0) {
            if (dim) {
                int red = (0xFF & (foreColor >> 16));
                int green = (0xFF & (foreColor >> 8));
                int blue = (0xFF & foreColor);
                // Dim color handling used by libvte which in turn took it from xterm
                // (https://bug735245.bugzilla-attachments.gnome.org/attachment.cgi?id=284267):
                red = red * 2 / 3;
                green = green * 2 / 3;
                blue = blue * 2 / 3;
                foreColor = 0xFF000000 + (red << 16) + (green << 8) + blue;
            }

            mTextPaint.setFakeBoldText(bold);
            mTextPaint.setUnderlineText(underline);
            mTextPaint.setTextSkewX(italic ? -0.35f : 0.f);
            mTextPaint.setStrikeThruText(strikeThrough);
            mTextPaint.setColor(foreColor);

            // The text alignment is the default Paint.Align.LEFT.
            if (!backgroundOnly) {
                if (usesSymbols) {
                    mSymbolsPaint.setColor(foreColor);
                    canvas.drawTextRun(text, startCharIndex, runWidthChars, startCharIndex, runWidthChars,
                        0, 0, false, mSymbolsPaint);
                } else {
                    canvas.drawTextRun(text, startCharIndex, runWidthChars, startCharIndex, runWidthChars,
                        left, y - mFontLineSpacingAndAscent, false, mTextPaint);
                }
            }
        }

        if (savedMatrix) canvas.restore();
        if (symbolsOnly && (effect & TextStyle.CHARACTER_ATTRIBUTE_INVISIBLE) == 0 && (underline || strikeThrough)) {
            // Keep Paint's ordinary terminal decoration metrics outside the glyph transform.
            canvas.drawText(" ", startColumn * mFontWidth, y - mFontLineSpacingAndAscent, mTextPaint);
        }
    }

    public float getFontWidth() {
        return mFontWidth;
    }

    public int getFontLineSpacing() {
        return mFontLineSpacing;
    }

    public int getFontLineSpacingAndAscent() {
        return mFontLineSpacingAndAscent;
    }
}
