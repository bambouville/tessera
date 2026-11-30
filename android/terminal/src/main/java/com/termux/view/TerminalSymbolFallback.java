package com.termux.view;

/** Mirrored in SwiftTerm's TerminalSymbolFallback; shared rule: SharedAssets/README.md. */
public final class TerminalSymbolFallback {
    public static final int PRIVATE_USE_BMP_START = 0xE000;
    public static final int PRIVATE_USE_BMP_END = 0xF8FF;
    public static final int PRIVATE_USE_PLANE_15_START = 0xF0000;
    public static final int PRIVATE_USE_PLANE_15_END = 0xFFFFD;
    public static final int PRIVATE_USE_PLANE_16_START = 0x100000;
    public static final int PRIVATE_USE_PLANE_16_END = 0x10FFFD;
    public static final int SYMBOL_CACHE_CAPACITY = 1024;
    public static final int SEPARATOR_START = 0xE0B0;
    public static final int SEPARATOR_END = 0xE0D7;
    public static final double SEPARATOR_BLEED_DEVICE_PIXELS = 0.5;

    private TerminalSymbolFallback() {}

    public static boolean isPrivateUse(int codePoint) {
        if (codePoint < PRIVATE_USE_BMP_START) return false;
        return codePoint <= PRIVATE_USE_BMP_END
            || (codePoint >= PRIVATE_USE_PLANE_15_START && codePoint <= PRIVATE_USE_PLANE_15_END)
            || (codePoint >= PRIVATE_USE_PLANE_16_START && codePoint <= PRIVATE_USE_PLANE_16_END);
    }

    public static boolean isSeparator(int codePoint) {
        return codePoint >= SEPARATOR_START && codePoint <= SEPARATOR_END;
    }

    public static boolean shouldSubstitute(int codePoint, int scalarCount, boolean ownFaceHasGlyph, boolean symbolsFaceHasGlyph) {
        return scalarCount == 1 && isPrivateUse(codePoint) && !ownFaceHasGlyph && symbolsFaceHasGlyph;
    }

    public static int allowedCells(int columns, boolean nextCellExists, boolean nextCellIsBlank) {
        return columns + (nextCellExists && nextCellIsBlank ? 1 : 0);
    }

    private static boolean hasInk(double minX, double minY, double maxX, double maxY) {
        return maxX > minX && maxY > minY;
    }

    public static double scaleX(int codePoint, int columns, boolean nextCellExists, boolean nextCellIsBlank,
                                double cellWidth, double advance, double minX, double minY, double maxX, double maxY,
                                double bleed) {
        boolean ink = hasInk(minX, minY, maxX, maxY);
        if (isSeparator(codePoint)) return ink ? (columns * cellWidth + 2 * bleed) / (maxX - minX)
            : columns * cellWidth / advance;
        double boxMinX = ink ? Math.min(0, minX) : 0;
        double boxMaxX = ink ? Math.max(advance, maxX) : advance;
        return Math.min(1, allowedCells(columns, nextCellExists, nextCellIsBlank) * cellWidth / (boxMaxX - boxMinX));
    }

    public static double scaleY(int codePoint, double scaleX, double cellHeight, double ascent, double descent,
                                double minX, double minY, double maxX, double maxY, double bleed) {
        return isSeparator(codePoint) ? (hasInk(minX, minY, maxX, maxY)
            ? (cellHeight + 2 * bleed) / (maxY - minY) : cellHeight / (ascent + descent)) : scaleX;
    }

    public static double offsetX(int codePoint, double scaleX, double minX, double minY, double maxX, double maxY,
                                 double bleed) {
        if (!hasInk(minX, minY, maxX, maxY)) return 0;
        return isSeparator(codePoint) ? -bleed - minX * scaleX : -Math.min(0, minX) * scaleX;
    }

    /** Baseline measured up from the bottom of the row; ascent and descent are positive. */
    public static double baseline(int codePoint, double scaleY, double cellHeight, double ascent, double descent,
                                  double minX, double minY, double maxX, double maxY, double bleed) {
        if (isSeparator(codePoint)) return hasInk(minX, minY, maxX, maxY)
            ? -bleed - minY * scaleY : descent * scaleY;
        return (cellHeight - (ascent - descent) * scaleY) / 2;
    }
}
