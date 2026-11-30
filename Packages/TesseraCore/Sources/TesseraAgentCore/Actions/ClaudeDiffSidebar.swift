import Foundation

/// The transcript boundary in one Claude screen. Text captures infer display
/// columns from graphemes. A validated native grid supplies its own columns.
struct ClaudeDiffSidebar {
    private let column: Int
    /// The first row whose rule crosses the divider: Claude's full-width
    /// composer starts here, and no row from here down is ever cut.
    let composerStart: Int
    /// Rows whose glyph at the divider is a horizontal rule, top to bottom.
    private let crossingRules: [Int]
    /// Whether a rule crosses the divider. A Claude dialog replaces the
    /// composer and keeps the divider on every row, so a crossing rule means
    /// the composer, or a draft, is on screen rather than a dialog.
    var hasCrossingRule: Bool { !crossingRules.isEmpty }
    private let dividerOffsets: [Int?]
    /// The number of visible scalars to retain in each cropped row.
    let rowLimits: [Int?]

    private struct Candidate {
        var matches = 0
        var leadingRails = 0
        var hasRightText = false
    }

    init?(rows: [String], screen: TerminalScreenEvidence? = nil) {
        guard rows.count >= 8, screen.map({ $0.cells.count == rows.count }) ?? true,
              rows.contains(where: { $0.contains("│") }) else { return nil }
        var candidates: [Int: Candidate] = [:]
        var dividers: [[Int: Int]] = []
        var nonblankBeforeRule: [Int: Int] = [:]
        var ruleRows: [Int: [Int]] = [:]
        var boxEdges: Set<Int> = []
        var nonblank = 0
        for (index, row) in rows.enumerated() {
            var offsets: [Int: Int] = [:]
            var lastContentColumn: Int?
            var leadingRail: Int?
            func record(_ glyph: Character?, column: Int, offset: Int, isWhitespace: Bool) {
                guard !isWhitespace else { return }
                if lastContentColumn == nil, let glyph, "│┃║".contains(glyph) { leadingRail = column }
                lastContentColumn = column
                guard column >= 20, let glyph else { return }
                switch glyph {
                case "│":
                    if nonblankBeforeRule[column] == nil { offsets[column] = offset }
                case "─", "━":
                    if nonblankBeforeRule[column] == nil { nonblankBeforeRule[column] = nonblank }
                    ruleRows[column, default: []].append(index)
                case "╮", "╯", "┐", "┘", "╗", "╝", "┤", "╢", "╣":
                    boxEdges.insert(column)
                default: break
                }
            }

            if let screen {
                var offset = 0
                for (column, cell) in screen.cells[index].enumerated() where cell.width > 0 {
                    let glyph = cell.text.count == 1 ? cell.text.first : nil
                    record(glyph, column: column, offset: offset, isWhitespace: cell.text.allSatisfy(\.isWhitespace))
                    offset += cell.text.unicodeScalars.count
                }
            } else {
                var column = 0
                var offset = 0
                for glyph in row {
                    record(glyph, column: column, offset: offset, isWhitespace: glyph.isWhitespace)
                    column += Self.width(of: glyph)
                    offset += glyph.unicodeScalars.count
                }
            }
            if let lastContentColumn {
                nonblank += 1
                for column in offsets.keys {
                    candidates[column, default: Candidate()].matches += 1
                    // With a blank left pane the first glyph is the divider itself.
                    if let leadingRail, leadingRail < column {
                        candidates[column, default: Candidate()].leadingRails += 1
                    }
                    if lastContentColumn > column {
                        candidates[column, default: Candidate()].hasRightText = true
                    }
                }
            }
            dividers.append(offsets)
        }
        // The first rule crossing a candidate column starts the full-width
        // composer. Only rows above it count or can be cut. Require a unique
        // most frequent divider at column 20 or later, on at least eight rows
        // and 90% of nonblank rows there, to exclude short transcript tables.
        // A sidebar can be empty. With no text to its right, reject a box's
        // right edge or a column with a leading rail on half its matches.
        let ranked = candidates.filter { column, candidate in
            candidate.hasRightText ||
                (!boxEdges.contains(column) && candidate.leadingRails * 2 < candidate.matches)
        }.sorted { $0.value.matches > $1.value.matches }
        guard let (column, candidate) = ranked.first, candidate.matches >= 8,
              ranked.dropFirst().first?.value.matches != candidate.matches,
              candidate.matches * 10 >= (nonblankBeforeRule[column] ?? nonblank) * 9 else { return nil }
        self.column = column
        crossingRules = ruleRows[column] ?? []
        composerStart = crossingRules.first ?? rows.count
        let offsets = dividers.map { $0[column] }
        dividerOffsets = offsets
        rowLimits = zip(rows, offsets).map { row, offset in
            offset.map { Self.trimmedScalarCount(in: row, before: $0) }
        }
    }

    func removing(from rows: [String]) -> [String] {
        zip(rows, rowLimits).map { row, limit in
            limit.map { String(row.unicodeScalars.prefix($0)) } ?? row
        }
    }

    func removing<StyledScalar>(from rows: [[StyledScalar]]) -> [[StyledScalar]] {
        // A painted caret can be an inverse-video blank after the draft.
        guard rows.count == dividerOffsets.count else { return rows }
        return zip(rows, dividerOffsets).map { row, limit in
            limit.map { Array(row.prefix($0)) } ?? row
        }
    }

    /// The captured row a cursor-line copy came from. Native callers can send
    /// the copy with its indentation trimmed, so match trimmed text: the given
    /// row first, then the last equal row.
    func matchedRow(for cursorLine: String, in capturedRows: [String], at row: Int? = nil) -> Int? {
        let trimmed = cursorLine.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ index: Int) -> Bool {
            capturedRows[index].trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        if let row, capturedRows.indices.contains(row), matches(row) { return row }
        return capturedRows.indices.last(where: matches)
    }

    /// A cursor-line copy is cut only through its matching captured row.
    func removing(from cursorLine: String, matching capturedRows: [String], at row: Int? = nil) -> String {
        guard let matched = matchedRow(for: cursorLine, in: capturedRows, at: row),
              rowLimits.indices.contains(matched), let limit = rowLimits[matched] else { return cursorLine }
        return String(capturedRows[matched].unicodeScalars.prefix(limit))
    }

    /// Whether the cursor sits on a row that this sidebar cuts.
    func cuts(cursorLine: String?, in capturedRows: [String], at row: Int?) -> Bool {
        let index = cursorLine.flatMap { matchedRow(for: $0, in: capturedRows, at: row) } ?? row
        guard let index, rowLimits.indices.contains(index) else { return false }
        return rowLimits[index] != nil
    }

    /// For composer evidence, which reads a draft at the cursor. Claude's
    /// composer spans the full width and is never cut, so a cursor on a cut
    /// row means the matching rows are the composer itself (for example a
    /// tall draft of table rows with its upper rule scrolled off). Keep every
    /// row whole then.
    static func forComposer(rows: [String], screen: TerminalScreenEvidence? = nil,
                            cursorRow: Int?, cursorLine: String? = nil) -> ClaudeDiffSidebar? {
        // Only a fully visible composer qualifies: its two plain rules cross
        // the divider and the cursor sits between them. A tall draft whose
        // upper rule scrolled off looks like a sidebar transcript otherwise.
        guard let sidebar = ClaudeDiffSidebar(rows: rows, screen: screen), sidebar.crossingRules.count >= 2 else { return nil }
        let upper = sidebar.crossingRules[0], lower = sidebar.crossingRules[1]
        // Claude draws both rules from the first column; draft lines, pasted
        // rules included, are indented under the prompt marker.
        func plainRule(_ index: Int) -> Bool {
            let row = rows[index].trimmingCharacters(in: .whitespaces)
            return rows[index].first.map { $0 == "─" || $0 == "━" } == true &&
                row.allSatisfy { $0 == "─" || $0 == "━" }
        }
        let cursor = cursorLine.flatMap { sidebar.matchedRow(for: $0, in: rows, at: cursorRow) } ?? cursorRow
        guard rows.indices.contains(lower), plainRule(upper), plainRule(lower),
              let cursor, upper < cursor, cursor < lower,
              !sidebar.cuts(cursorLine: cursorLine, in: rows, at: cursorRow) else { return nil }
        return sidebar
    }

    func leftColumns(at row: Int) -> Int? { rowLimits[row] == nil ? nil : column }

    private static func trimmedScalarCount(in row: String, before offset: Int) -> Int {
        let prefix = row.unicodeScalars.prefix(offset)
        return offset - prefix.reversed().prefix(while: { $0.properties.isWhitespace }).count
    }

    /// tmux expands tabs in captures and the caller has removed ANSI escapes.
    private static func width(of glyph: Character) -> Int {
        if let ascii = glyph.asciiValue { return ascii == 9 || (32...126).contains(ascii) ? 1 : 0 }
        let scalars = glyph.unicodeScalars
        // A flag, keycap, or ZWJ emoji occupies one two-cell glyph. VS16
        // requests emoji presentation for a base with a text default.
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) ||
            ((scalars.contains("\u{FE0F}") || scalars.contains("\u{20E3}")) &&
                scalars.contains(where: { $0.properties.isEmoji })) {
            return 2
        }
        return scalars.reduce(0) { width, scalar in
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .format, .control: return width
            default: return width + (isEastAsianWide(scalar.value) ? 2 : 1)
            }
        }
    }

    private static func isEastAsianWide(_ value: UInt32) -> Bool {
        // Wide and fullwidth blocks. Ambiguous characters (including the
        // box-drawing block) use the terminal's usual one-cell width.
        switch value {
        case 0x1100...0x115f, 0x2329...0x232a, 0x2630...0x2637, 0x268a...0x268f,
             0x2e80...0x303e, 0x3041...0x3247, 0x3250...0xa4c6, 0xa960...0xa97c, 0xac00...0xd7a3,
             0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6b, 0xff01...0xff60, 0xffe0...0xffe6,
             0x16fe0...0x18dff, 0x1aff0...0x1b2ff, 0x1d300...0x1d376,
             0x1f200...0x1f251, 0x1f260...0x1f265, 0x20000...0x3fffd:
            return true
        default: return false
        }
    }
}
