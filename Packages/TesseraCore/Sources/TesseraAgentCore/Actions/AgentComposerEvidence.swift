import Foundation

/// Display evidence only: callers must still prove the exact live route, require
/// a fresh before/after capture, and never replay an ambiguous terminal write.
public enum AgentComposerEvidence {
    public enum Safety: Equatable { case readyReturn, readyTab, blocked, occupied, unavailable }

    /// Codex uses the double chevron for ultra effort; max keeps the single
    /// chevron, including while its ignition particles animate around it.
    private static func isPromptMarker(_ scalar: Unicode.Scalar, provider: String) -> Bool {
        provider == "codex" ? scalar == "›" || scalar == "»" : scalar == "❯"
    }

    private static func isPromptLine(_ line: String, provider: String) -> Bool {
        guard let first = line.unicodeScalars.first, isPromptMarker(first, provider: provider) else { return false }
        return line.count == 1 || line.dropFirst().first?.isWhitespace == true
    }

    /// Claude Code (2.1.325) and Codex (0.169) enter a shell mode when a draft
    /// starts with `!`, pasted or typed: the prompt glyph becomes `!`, the
    /// draft holds only the command, and the footer names the mode. An echoed
    /// shell command in the transcript has the same row shape, so the mode is
    /// recognized only with the composer's own frame around it.
    private static func isShellPromptLine(_ line: String) -> Bool {
        line.first == "!" && (line.count == 1 || line.dropFirst().first?.isWhitespace == true)
    }

    private static func isClaudeShellFrame(_ lines: [String], start: Int, cursorRow: Int) -> Bool {
        func isRule(_ line: String) -> Bool { line.count >= 3 && line.allSatisfy { "─━".contains($0) } }
        let below = cursorRow + 1
        return start > 0 && isRule(lines[start - 1]) && lines.indices.contains(below) && isRule(lines[below]) &&
            lines.dropFirst(below + 1).prefix(4).contains { $0.hasPrefix("! for shell mode") }
    }

    /// The shell-mode composer at `start` holds exactly `command`, with the
    /// cursor on its last row. Claude boxes it between rules above "! for
    /// shell mode" (a status line may come first); Codex pads it with blank
    /// rows above its footer and right-aligns "Shell mode" on the bottom row.
    /// Rows are trimmed.
    private static func shellComposerHolds(_ command: String, provider: String, lines: [String], start: Int, cursorRow: Int) -> Bool {
        guard start <= cursorRow, cursorRow - start < 128, lines.indices.contains(cursorRow), isShellPromptLine(lines[start]) else { return false }
        func isRule(_ line: String) -> Bool { line.count >= 3 && line.allSatisfy { "─━".contains($0) } }
        let below = cursorRow + 1
        switch provider {
        case "claude":
            guard isClaudeShellFrame(lines, start: start, cursorRow: cursorRow) else { return false }
        case "codex":
            // Blank rows, then the footer: the mode's row under an optional
            // status line (wrapped on a phone, so up to three rows).
            guard let last = lines.lastIndex(where: { !$0.isEmpty }), last > cursorRow, lines[last].hasSuffix("Shell mode") else { return false }
            var footer = last
            while footer > below, last - footer < 3, !lines[footer - 1].isEmpty { footer -= 1 }
            guard footer > below, footer == last || lines[footer].contains(" · "),
                  lines[below..<footer].allSatisfy(\.isEmpty) else { return false }
        default: return false
        }
        let rows = lines[start...cursorRow].enumerated().map { offset, row in
            offset == 0 ? String(row.dropFirst()).trimmingCharacters(in: .whitespaces) : row
        }
        guard !rows.contains(where: isRule) else { return false }
        let command = command.trimmingCharacters(in: .whitespaces)
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Each row is compared exactly. A wrap may consume the spaces at its
        // boundary (rows are trimmed), and only there: a space inside a row,
        // such as one in a quoted argument, must be the command's own.
        var rest = Substring(command)
        for (index, row) in rows.enumerated() {
            if index > 0 { rest = rest.drop(while: \.isWhitespace) }
            guard rest.hasPrefix(row) else { return false }
            rest = rest.dropFirst(row.count)
        }
        return rest.isEmpty
    }

    /// Check the input surface, not the draft's rendering or configurable footer.
    /// Cursor visibility is the VT mode, never the cursor's blink phase.
    /// `literalImagePathsOnly` is an opt-in after the normal image wait: the
    /// entire Claude draft must still match as plain text, without markers.
    public static func safety(provider: String, visibleText: String, cursorRow: Int?, cursorColumn: Int? = nil, cursorVisible: Bool?, requireEmpty: Bool, queueWhenWorking: Bool, text: String? = nil, screen: TerminalScreenEvidence? = nil, literalImagePathsOnly: Bool = false) -> Safety {
        let capturedRows: [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]]?
        let capturedText: String
        if let screen {
            guard screen.cursorRow == cursorRow, screen.cursorColumn == cursorColumn,
                  screen.cursorVisible == cursorVisible, let rows = screen.styledRows else { return .unavailable }
            capturedRows = rows
            capturedText = rows.map { String(String.UnicodeScalarView($0.map(\.scalar))) }.joined(separator: "\n")
        } else {
            capturedRows = nil
            capturedText = visibleText
        }
        guard ["codex", "claude"].contains(provider), capturedText.utf8.count <= 65_536,
              let visible = plain(capturedText), let cursorRow, let cursorVisible else { return .unavailable }
        let capturedLines = visible.components(separatedBy: "\n")
        let sidebar = provider == "claude"
            ? ClaudeDiffSidebar.forComposer(rows: capturedLines, screen: screen, cursorRow: cursorRow) : nil
        let rawLines = sidebar?.removing(from: capturedLines) ?? capturedLines
        let claudeStyledRows = sidebar.flatMap { sidebar in
            (capturedRows ?? dimStyledRows(capturedText)).map { sidebar.removing(from: $0) }
        } ?? capturedRows
        let trimmedLines = rawLines.map { $0.trimmingCharacters(in: .whitespaces) }
        let hasCursor = cursorVisible || (provider == "claude" && claudeSoftwareCursor(capturedText,
            cursorRow: cursorRow, cursorColumn: cursorColumn, requireEmpty: requireEmpty, text: text,
            screen: screen, capturedRows: claudeStyledRows,
            cursorLine: capturedLines.indices.contains(cursorRow) ? capturedLines[cursorRow] : nil,
            rawLines: rawLines, sidebar: sidebar))
        guard trimmedLines.indices.contains(cursorRow) else { return hasCursor ? .unavailable : .blocked }
        var lines = trimmedLines
        var codexPlaceholder = false
        if provider == "codex", requireEmpty,
           let empty = codexDimPlaceholderLines(capturedText, cursorRow: cursorRow, cursorColumn: cursorColumn, capturedRows: capturedRows) {
            lines = empty
            codexPlaceholder = true
        }
        if provider == "claude", requireEmpty, let cursorColumn,
           let empty = claudeDimPlaceholderLines(capturedText, cursorRow: cursorRow, cursorColumn: cursorColumn, capturedRows: claudeStyledRows) { lines = empty }
        let shellCommand = text.flatMap { AgentTextInsertion.shellCommand(provider: provider, text: $0) }
        if provider == "claude", shellCommand == nil, let shellStart = lines[...cursorRow].lastIndex(where: isShellPromptLine),
           isClaudeShellFrame(lines, start: shellStart, cursorRow: cursorRow) { return .unavailable }
        let start = lines[...cursorRow].lastIndex {
            isPromptLine($0, provider: provider) || (shellCommand != nil && isShellPromptLine($0))
        }
        let shellPrompt = start.map { isShellPromptLine(lines[$0]) } == true
        let footer = provider == "claude"
            ? claudeFooter(rawLines, in: trimmedLines[(cursorRow + 1)...], start: start,
                          checkingShellCommand: hasCursor && shellPrompt) : nil
        if footer?.vetoed == true { return .unavailable }
        if provider == "claude" {
            if let refusal = claudeDialogRefusal(rawLines: rawLines, lines: lines, start: start,
                cursorRow: cursorRow, separator: footer?.separator, customFooter: footer?.custom == true) {
                return refusal
            }
        } else if let request = AgentPromptObservationRequest(providerID: .codex, visibleText: visible, currentCursorLine: lines[cursorRow]),
                  AgentPromptGrammar.observe(request)?.blocksComposer == true {
            return .blocked
        }
        guard hasCursor else { return .blocked }
        guard let start, cursorRow - start < 128 else { return .unavailable }
        let customSeparator = footer.flatMap { $0.custom ? $0.separator : nil }
        if shellPrompt {
            // Only a `!` send's own complete command earns Return in shell
            // mode. Empty checks and Tab-to-queue keep the normal composer.
            guard !requireEmpty, !queueWhenWorking, let shellCommand,
                  customSeparator == nil || customSeparator == cursorRow + 1,
                  shellComposerHolds(shellCommand, provider: provider, lines: lines, start: start, cursorRow: cursorRow) else { return .unavailable }
            return .readyReturn
        }
        let first = String(lines[start].dropFirst()).trimmingCharacters(in: .whitespaces)
        if !requireEmpty, let text, let images = AgentTextInsertion.codexImages(provider: provider, text: text) {
            let rendered = images.submittedText.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
            guard matches(provider: provider, visibleText: capturedText, cursorLine: lines[cursorRow],
                text: rendered, cursorRow: cursorRow) else { return .unavailable }
        }
        if !requireEmpty, let text, provider == "claude", AgentTextInsertion.images(provider: provider, text: text) != nil {
            // Only a complete marker rendering can authorize Return, except
            // when the caller explicitly requests the fully literal fallback.
            guard presence(provider: provider, visibleText: capturedText, cursorLine: capturedLines[cursorRow], text: text,
                           cursorRow: cursorRow, literalImagePathsOnly: literalImagePathsOnly,
                           checkClaudeDialog: false, screen: screen, requiresClaudeImageMarkers: !literalImagePathsOnly) == .present
            else { return .unavailable }
        }
        if requireEmpty {
            guard cursorRow == start, first.isEmpty else { return .occupied }
            let following = lines.dropFirst(start + 1)
            if provider == "claude" {
                guard let rule = customSeparator ?? following.firstIndex(where: {
                    $0.count >= 3 && $0.allSatisfy { "─━".contains($0) }
                }) else { return .unavailable }
                guard lines[(start + 1)..<rule].allSatisfy(\.isEmpty) else { return .occupied }
            } else if codexPlaceholder, let last = following.lastIndex(where: { !$0.isEmpty }) {
                // Codex paints its placeholder only over an empty input. Its
                // footer may be custom, and a phone wraps its status line
                // (Codex 0.169: "GPT-6-Sol default · <cwd>" over two rows), so
                // up to four bottom rows under a blank row may be footer;
                // anything between must still be blank.
                var block = last
                while block > start + 1, last - block < 3, !lines[block - 1].isEmpty { block -= 1 }
                let footer = min(codexFooterStart(lines) ?? last, lines[block - 1].isEmpty ? block : last)
                guard footer > start + 1, lines[(start + 1)..<footer].allSatisfy(\.isEmpty) else { return .occupied }
            } else if !codexPlaceholder, let last = following.lastIndex(where: { !$0.isEmpty }) {
                let footer = codexFooterStart(lines) ?? last
                guard footer > start + 1, lines[(start + 1)..<footer].allSatisfy(\.isEmpty) else { return .occupied }
            }
        }
        // Preserve queue intent even if the output stream has not redrawn the
        // queue hint yet. Never turn a Queue action into an Enter/steer action.
        if provider == "codex", queueWhenWorking { return .readyTab }
        return .readyReturn
    }
    public enum Presence: Sendable { case present, absent, unavailable }

    /// Content-free layout facts for a refused input surface: row indices and
    /// flags only, never cell text, so a field log can say which rule failed.
    public static func diagnosticShape(provider: String, visibleText: String, cursorRow: Int?, cursorColumn: Int?,
                                       cursorVisible: Bool?, screen: TerminalScreenEvidence? = nil) -> String {
        guard let visible = plain(visibleText) else { return "escapes=unparsed" }
        let rows = visible.components(separatedBy: "\n")
        let sidebar = provider == "claude" && visibleText.utf8.count <= 65_536 ? ClaudeDiffSidebar(rows: rows) : nil
        let lines = (sidebar?.removing(from: rows) ?? rows).map { $0.trimmingCharacters(in: .whitespaces) }
        let markerRow = lines.lastIndex { isPromptLine($0, provider: provider) }
        let rule = markerRow.flatMap { start in
            lines.indices.dropFirst(start + 1).first { lines[$0].count >= 3 && lines[$0].allSatisfy { "─━".contains($0) } }
        }
        let markerEmpty = markerRow.map { lines[$0].dropFirst().trimmingCharacters(in: .whitespaces).isEmpty }
        func flag(_ value: Bool?) -> String { value.map { $0 ? "1" : "0" } ?? "nil" }
        let screenCursor = screen.map { $0.cursorRow == cursorRow && $0.cursorColumn == cursorColumn && $0.cursorVisible == cursorVisible }
        return "rows=\(lines.count) cursor=\(cursorRow ?? -1):\(cursorColumn ?? -1) cursorVisible=\(flag(cursorVisible)) " +
            "marker=\(markerRow ?? -1) markerEmpty=\(flag(markerEmpty)) rule=\(rule ?? -1) screen=\(flag(screenCursor))"
    }

    /// Accept only captured SGR, never cursor motion, erase commands or an
    /// unknown attribute. Color parameters are not style attributes.
    private static func dimStyledRows(_ value: String) -> [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]]? {
        let scalars = Array(value.unicodeScalars)
        var rows: [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]] = [[]]
        var dim = false
        var inverse = false
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == 27 {
                if index + 1 < scalars.count, scalars[index + 1] == "]" {
                    // tmux captures OSC 8 links; their labels alone occupy cells.
                    let start = index
                    guard index + 3 < scalars.count, scalars[index + 2] == "8", scalars[index + 3] == ";" else { return nil }
                    index += 4
                    var hasURISeparator = false
                    var terminated = false
                    while index < scalars.count, index - start < 4_096 {
                        let body = scalars[index]
                        if body == "\u{7}" {
                            guard hasURISeparator else { return nil }
                            index += 1
                            terminated = true
                            break
                        }
                        if body.value == 27 {
                            guard hasURISeparator, index + 1 < scalars.count, scalars[index + 1] == "\\",
                                  index + 1 - start < 4_096 else { return nil }
                            index += 2
                            terminated = true
                            break
                        }
                        guard !CharacterSet.controlCharacters.contains(body) else { return nil }
                        if body == ";" { hasURISeparator = true }
                        index += 1
                    }
                    guard terminated else { return nil }
                    continue
                }
                index += 1
                guard index < scalars.count, scalars[index] == "[" else { return nil }
                index += 1
                var parameters = ""
                while index < scalars.count, scalars[index] != "m" {
                    guard parameters.count < 96, (48...57).contains(scalars[index].value) || scalars[index] == ";" else { return nil }
                    parameters.unicodeScalars.append(scalars[index]); index += 1
                }
                guard index < scalars.count else { return nil }
                let fields = parameters.isEmpty ? [0] : parameters.split(separator: ";", omittingEmptySubsequences: false).compactMap { Int($0) }
                guard parameters.isEmpty || fields.count == parameters.split(separator: ";", omittingEmptySubsequences: false).count else { return nil }
                var field = 0
                while field < fields.count {
                    switch fields[field] {
                    case 0: dim = false; inverse = false
                    case 22: dim = false
                    case 2: dim = true
                    case 7: inverse = true
                    case 27: inverse = false
                    case 38, 48:
                        // The 2 in truecolor is a color mode, not DIM.
                        guard field + 1 < fields.count else { return nil }
                        let count = fields[field + 1] == 2 ? 3 : fields[field + 1] == 5 ? 1 : 0
                        guard count > 0, field + 1 + count < fields.count,
                              fields[(field + 2)...(field + 1 + count)].allSatisfy({ (0...255).contains($0) }) else { return nil }
                        field += count + 1
                    case 1, 3, 4, 9, 23, 24, 29, 30...37, 39, 40...47, 49, 90...97, 100...107: break
                    default: return nil
                    }
                    field += 1
                }
            } else if scalar == "\n" { rows.append([]) }
            else if scalar != "\r" { rows[rows.count - 1].append((scalar, dim, inverse)) }
            index += 1
        }
        return rows
    }

    /// Claude's focused input paints one inverse cell and deliberately hides
    /// the hardware cursor. An arbitrary hidden cursor is still blocked.
    /// Empty-input proof below must independently find the DIM suggestion;
    /// post-insertion proof must still match the complete requested payload.
    private static func claudeSoftwareCursor(_ value: String, cursorRow: Int, cursorColumn: Int?,
        requireEmpty: Bool, text: String?, screen: TerminalScreenEvidence?,
        capturedRows: [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]]?, cursorLine: String?, rawLines: [String],
        sidebar: ClaudeDiffSidebar?) -> Bool {
        guard let cursorColumn, cursorColumn >= 0 else { return false }
        if let screen {
            guard screen.cells.indices.contains(cursorRow), screen.cells[cursorRow].indices.contains(cursorColumn) else { return false }
            let captured = screen.cells[cursorRow]
            let row = captured.prefix(sidebar?.leftColumns(at: cursorRow) ?? captured.count)
            guard row.indices.contains(cursorColumn) else { return false }
            let caret = row[cursorColumn]
            return caret.width > 0 && caret.text.count == 1 && caret.style & 8 != 0 && caret.style & 16 == 0 &&
                row.filter({ $0.width > 0 && $0.style & 8 != 0 }).count == 1
        }
        guard let rows = capturedRows ?? dimStyledRows(value), rows.indices.contains(cursorRow) else { return false }
        let row = rows[cursorRow]
        guard let start = row.firstIndex(where: \.inverse),
              let glyph = String(String.UnicodeScalarView(row.dropFirst(start).map(\.scalar))).first else { return false }
        let end = start + glyph.unicodeScalars.count
        guard row[start..<end].allSatisfy(\.inverse), row[end...].allSatisfy({ !$0.inverse }) else { return false }
        // These prefixes have an exact one-cell representation. Never guess
        // Unicode display widths from an ANSI capture; native grids already
        // carry physical columns. For wrapped Unicode text, exact complete
        // payload presence plus the sole painted caret provides the proof.
        if row[..<start].allSatisfy({ (32...126).contains($0.scalar.value) || $0.scalar == "❯" || $0.scalar == "\u{00a0}" }) {
            return cursorColumn == start
        }
        guard !requireEmpty, let text else { return false }
        if let command = AgentTextInsertion.shellCommand(provider: "claude", text: text) {
            let lines = rawLines.map { $0.trimmingCharacters(in: .whitespaces) }
            if lines.indices.contains(cursorRow), let start = lines[...cursorRow].lastIndex(where: isShellPromptLine),
               shellComposerHolds(command, provider: "claude", lines: lines, start: start, cursorRow: cursorRow) { return true }
        }
        // This proves the caret for safety, which checks the whole screen for dialogs.
        return presence(provider: "claude", visibleText: value, cursorLine: cursorLine, text: text, cursorRow: cursorRow,
                        literalImagePathsOnly: false, checkClaudeDialog: false) == .present
    }

    /// Claude's empty placeholder is DIM. The focused cursor can repaint its
    /// first glyph without DIM, including a reverse-video software cursor. A
    /// fresh physical cursor at the input origin plus DIM evidence beyond that
    /// glyph distinguishes a suggestion from a typed draft or inline completion.
    /// Missing style/column evidence remains occupied rather than being erased.
    private static func claudeDimPlaceholderLines(_ value: String, cursorRow: Int, cursorColumn: Int, capturedRows: [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]]? = nil) -> [String]? {
        guard let rows = capturedRows ?? dimStyledRows(value), rows.indices.contains(cursorRow) else { return nil }
        var result = rows.map { String(String.UnicodeScalarView($0.map(\.scalar))).trimmingCharacters(in: .whitespaces) }
        let row = rows[cursorRow]
        func padding(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "\u{00a0}" }
        let marker = row.prefix(while: { padding($0.scalar) }).count
        let origin = marker + 2
        guard origin < row.count, row[marker].scalar == "❯", padding(row[marker + 1].scalar),
              cursorColumn == origin,
              let rule = result.indices.dropFirst(cursorRow + 1).first(where: {
                  result[$0].count >= 3 && result[$0].allSatisfy { "─━".contains($0) }
              }), rule - cursorRow < 128 else { return nil }
        // Columns before the suggestion contain only one-cell padding/prompt.
        // Its first grapheme may itself span multiple cells or Unicode scalars.
        guard let firstGlyph = String(String.UnicodeScalarView(row.dropFirst(origin).map(\.scalar))).first else { return nil }
        let cursorGlyphEnd = origin + firstGlyph.unicodeScalars.count
        let cursorGlyphIsDim = row[origin..<cursorGlyphEnd].allSatisfy(\.dim)
        var hasDimGlyph = false
        for index in cursorRow..<rule {
            let start = index == cursorRow ? origin : 0
            for column in start..<rows[index].count {
                let cell = rows[index][column]
                guard cell.scalar.value >= 32, cell.scalar.value != 127 else { return nil }
                if cell.scalar.properties.isWhitespace { continue }
                if cell.dim {
                    if index != cursorRow || column >= cursorGlyphEnd || cursorGlyphIsDim { hasDimGlyph = true }
                    continue
                }
                guard index == cursorRow, column < cursorGlyphEnd else { return nil }
            }
        }
        guard hasDimGlyph else { return nil }
        result[cursorRow] = "❯"
        for index in (cursorRow + 1)..<rule { result[index] = "" }
        return result
    }

    /// Codex paints its empty placeholder DIM and can overlay braille particles
    /// in the surrounding padding. Never discard braille from arbitrary input:
    /// prove the placeholder is DIM before normalizing its decoration. Codex
    /// releases word it differently ("Ask Codex to do anything", rotating
    /// prompts such as "Implement {feature}"); typed drafts are never DIM, so
    /// any wording counts once the cursor is proven at the input origin.
    /// Without column evidence only the long-standing literal does.
    /// Raw/colorless captures remain conservative when animation obscures them.
    private static func codexDimPlaceholderLines(_ value: String, cursorRow: Int, cursorColumn: Int?, capturedRows: [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]]? = nil) -> [String]? {
        guard let rows = capturedRows ?? dimStyledRows(value) else { return nil }
        guard rows.indices.contains(cursorRow) else { return nil }
        func particle(_ scalar: Unicode.Scalar) -> Bool { (0x2800...0x28ff).contains(scalar.value) }
        let row = rows[cursorRow].map { (scalar: particle($0.scalar) ? Unicode.Scalar(32)! : $0.scalar, dim: $0.dim) }
        func padding(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "\u{00a0}" }
        let marker = row.prefix(while: { padding($0.scalar) }).count
        guard marker + 2 < row.count, isPromptMarker(row[marker].scalar, provider: "codex"), padding(row[marker + 1].scalar),
              cursorColumn == nil || cursorColumn == marker + 2 else { return nil }
        var candidate = row.dropFirst(marker + 2)
        while candidate.first?.scalar.properties.isWhitespace == true { candidate = candidate.dropFirst() }
        while candidate.last?.scalar.properties.isWhitespace == true { candidate = candidate.dropLast() }
        let wording = String(String.UnicodeScalarView(candidate.map(\.scalar)))
        guard !candidate.isEmpty, candidate.allSatisfy({ $0.dim && $0.scalar.value >= 32 && $0.scalar.value != 127 }),
              wording == "Ask Codex to do anything" || cursorColumn == marker + 2 else { return nil }
        var result = rows.map { String(String.UnicodeScalarView($0.map(\.scalar))).trimmingCharacters(in: .whitespaces) }
        result[cursorRow] = String(row[marker].scalar)
        for row in (cursorRow + 1)..<rows.count {
            if rows[row].allSatisfy({ $0.scalar.properties.isWhitespace || particle($0.scalar) }) { result[row] = "" }
        }
        return result
    }
    public enum SubmissionKey { case `return`, tab }

    /// The busy Codex composer advertises Tab for queueing; Enter would steer
    /// the active turn. Select the key only from a complete, matching composer.
    public static func submissionKey(provider: String, visibleText: String, cursorLine: String?, text: String, queueWhenWorking: Bool, cursorRow: Int? = nil) -> SubmissionKey? {
        guard presence(provider: provider, visibleText: visibleText, cursorLine: cursorLine, text: text, cursorRow: cursorRow) == .present else { return nil }
        if provider == "codex", queueWhenWorking, let visible = plain(visibleText) {
            let rows = visible.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if let footer = rows.last(where: { !$0.isEmpty }), isCodexQueueFooter(footer) { return .tab }
            // A turn still on screen ("• Working (12s • esc to interrupt)")
            // without its queue hint is a frame in flux: Return would steer
            // that turn, so select no key. Output that merely quotes the
            // phrase is not the status row.
            if rows.contains(where: {
                $0.range(of: #"^• [^()]*\([^()]*esc to interrupt\)"#, options: .regularExpression) != nil
            }) { return nil }
        }
        return .return
    }

    public static func matches(provider: String, visibleText: String, cursorLine: String?, text: String, cursorRow: Int? = nil) -> Bool {
        presence(provider: provider, visibleText: visibleText, cursorLine: cursorLine, text: text, cursorRow: cursorRow) == .present
    }

    /// Absence is meaningful only within a complete, recognized composer.
    /// Unknown layouts and partial captures must not confirm submission.
    public static func presence(provider: String, visibleText: String, cursorLine: String?, text: String, cursorRow: Int? = nil, literalImagePathsOnly: Bool = false) -> Presence {
        presence(provider: provider, visibleText: visibleText, cursorLine: cursorLine, text: text, cursorRow: cursorRow,
                 literalImagePathsOnly: literalImagePathsOnly, checkClaudeDialog: true)
    }

    private static func presence(provider: String, visibleText: String, cursorLine: String?, text: String, cursorRow: Int?,
                                 literalImagePathsOnly: Bool, checkClaudeDialog: Bool, screen: TerminalScreenEvidence? = nil,
                                 requiresClaudeImageMarkers: Bool = false) -> Presence {
        guard text.utf8.count <= 32_768, !text.isEmpty,
              !text.unicodeScalars.contains(where: { ($0.value < 32 && !($0.value == 10 && cursorRow != nil)) || $0.value == 127 }),
              visibleText.utf8.count <= 65_536,
              let cursorLine, cursorLine.utf8.count <= 4_096,
              let visible = plain(visibleText), let cursor = plain(cursorLine)
        else { return .unavailable }
        // Terminal captures trim row padding, so leading/trailing draft spaces
        // cannot be distinguished from display margins. Compare the visible
        // content without changing the bytes the caller sends. Interior text
        // remains exact, and whitespace-only/control-character drafts fail.
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unavailable }
        let capturedLines = visible.components(separatedBy: "\n")
        let sidebar = provider == "claude"
            ? ClaudeDiffSidebar.forComposer(rows: capturedLines, screen: screen, cursorRow: cursorRow, cursorLine: cursor) : nil
        let rawLines = sidebar?.removing(from: capturedLines) ?? capturedLines
        let current = (sidebar?.removing(from: cursor, matching: capturedLines, at: cursorRow) ?? cursor)
            .trimmingCharacters(in: .whitespaces)
        guard !current.isEmpty || cursorRow != nil else { return .unavailable }
        let lines = rawLines.map { $0.trimmingCharacters(in: .whitespaces) }
        switch provider {
        case "codex", "claude": break
        // Providers without a wrapped-composer grammar retain their existing
        // exact cursor-row evidence; do not impose Codex/Claude footer rules.
        default: return current.contains(text) ? .present : .absent
        }
        // Claude renders a nonbreaking space after its prompt glyph. Treat
        // horizontal whitespace as a structural separator, not payload text.
        guard let start = lines.lastIndex(where: { isPromptLine($0, provider: provider) }),
              let last = lines.lastIndex(where: { !$0.isEmpty }), last >= start else { return .unavailable }
        let images = provider == "claude" ? AgentTextInsertion.images(provider: provider, text: text) : nil
        let footer: Int
        var customClaudeFooter = false
        if provider == "codex" {
            // The footer is bottom-anchored; an arbitrary last line cannot
            // establish the composer's boundary. Without a recognized footer
            // a complete capture may end at the cursor-owned composer. The
            // exact payload and no-content-after-cursor checks below still
            // reject extra draft text and unknown trailing UI.
            footer = codexFooterStart(lines) ?? lines.count
        } else {
            guard last > start else { return .unavailable }
            guard let frame = claudeFooter(rawLines, in: lines[(start + 1)...last], start: start), !frame.vetoed else { return .unavailable }
            footer = frame.separator
            customClaudeFooter = frame.custom
        }
        let cursorRows: [Int]
        if let cursorRow {
            guard (start..<footer).contains(cursorRow), lines.indices.contains(cursorRow), lines[cursorRow] == current else { return .unavailable }
            cursorRows = [cursorRow]
        } else {
            cursorRows = (start..<footer).filter { lines[$0] == current }
        }
        guard cursorRows.count == 1, let end = cursorRows.first, end - start < 128,
              lines[(end + 1)..<footer].allSatisfy(\.isEmpty)
        else { return .unavailable }
        if provider == "claude", checkClaudeDialog,
           claudeDialogRefusal(rawLines: rawLines, lines: lines, start: start,
               cursorRow: end, separator: footer, customFooter: customClaudeFooter) != nil {
            return .unavailable
        }
        let chunks = (start...end).map { index in
            index == start ? String(lines[index].dropFirst()).trimmingCharacters(in: .whitespaces) : lines[index]
        }
        let compactDraft = chunks.joined().filter { !$0.isWhitespace }
        if images != nil, compactDraft.isEmpty, lines[..<start].reversed().prefix(while: {
            $0.count < 3 || !$0.allSatisfy { "─━-".contains($0) }
        }).contains(where: { isPromptLine($0, provider: provider) }) {
            // A chevron on a continuation row cannot establish an empty box.
            return .unavailable
        }
        // A retained payload with added prefix/suffix is not departure. Ignore
        // whitespace conservatively here so visual wraps cannot hide retention.
        let compactText = text.filter { !$0.isWhitespace }
        // An image paste can be partially redrawn or converted. Wait for the
        // composer to clear before treating a changed draft as departure.
        let mismatch: Presence = compactDraft.contains(compactText) || (images != nil && !compactDraft.isEmpty)
            ? .unavailable : .absent
        let claudeColumns: Int?
        if provider == "claude", AgentPromptScreens.isRule(rawLines[footer]), rawLines[footer].hasPrefix("─") {
            let width = lines[footer].count
            claudeColumns = rawLines.allSatisfy { $0.count <= width } ? width : nil
        } else {
            claudeColumns = nil
        }
        func provesClaudeWrap(after row: Int, continuing next: Substring? = nil) -> Bool {
            // At a word boundary the TUI may move a whole word to the next
            // row when there is no room for its leading spaces and the word.
            let needed: Int?
            if let next, next.first == " " {
                let spaces = next.prefix(while: { $0 == " " })
                let word = next.dropFirst(spaces.count).prefix(while: { !$0.isWhitespace })
                needed = claudeCellWidth(word).map { spaces.count + $0 }
            } else {
                needed = 1
            }
            // Continuing text may wrap inside Claude's gutter. A caret alone
            // on the next row still needs a full row: 2.1.302 keeps its caret
            // in the gutter after a row it filled.
            let gutter = next == nil ? 0 : claudeRightGutter
            if let screen {
                if next != nil, screen.wrappedRows[row + 1] { return true }
                let columns = sidebar?.leftColumns(at: row) ?? screen.columns
                let cells = screen.cells[row].prefix(columns)
                guard let last = cells.lastIndex(where: { !$0.text.allSatisfy(\.isWhitespace) }) else { return false }
                return columns - last - cells[last].width < (needed ?? 1) + gutter
            }
            // The stock footer also allows cropped boxes. Without both
            // rules, keep the existing word-boundary matching for text captures.
            if next?.first == " ", start == 0 || lines[start - 1] != lines[footer] {
                // The optional space after a leading image does not justify
                // a wrap when the remaining footer rule proves the width.
                let leadingMarker = row == start && chunks[0].hasPrefix("[Image #") && chunks[0].hasSuffix("]")
                if claudeColumns == nil || !leadingMarker { return true }
            }
            guard let columns = sidebar?.leftColumns(at: row) ?? claudeColumns else { return false }
            let content = AgentPromptGrammar.trimmingTrailingPadding(rawLines[row])
            guard let width = claudeCellWidth(content[...]), let needed else {
                // A tmux text capture doesn't encode widths for unknown glyphs.
                return next != nil || reachesRightEdge(rawLines, row: row)
            }
            return columns - width < needed + gutter
        }
        func draftPresence(matching expected: String) -> Presence {
            var remaining = expected[...]
            for (offset, chunk) in chunks.enumerated() {
                // A visual wrap can consume spaces or split a word. Only at that
                // boundary may padding differ; all characters inside a row stay exact.
                if offset > 0 {
                    while remaining.first == " " { remaining = remaining.dropFirst() }
                    if cursorRow != nil, remaining.first == "\n" { remaining = remaining.dropFirst() }
                    // A payload that fills the wrap width parks the cursor alone
                    // on the next row. Only a row reaching the right edge proves
                    // that wrap; after a short row it is a typed newline.
                    else if chunk.isEmpty, !(cursorRow != nil && remaining.isEmpty && offset == chunks.count - 1 &&
                        (provider == "claude" ? provesClaudeWrap(after: end - 1) : reachesRightEdge(rawLines, row: end - 1))) {
                        return .unavailable
                    }
                    if !remaining.hasPrefix(chunk) {
                        while remaining.first == " " { remaining = remaining.dropFirst() }
                    }
                }
                guard remaining.hasPrefix(chunk) else { return mismatch }
                remaining = remaining.dropFirst(chunk.count)
                if images != nil, offset + 1 < chunks.count {
                    let row = start + offset
                    let afterSpaces = remaining.drop(while: { $0 == " " })
                    if afterSpaces.first == "\n" {
                        let raw = rawLines[row]
                        // A short capture row still shows the typed spaces before
                        // a newline. A full grid row combines typed spaces and
                        // padding in the same cells. Claude can also erase a row
                        // it shortened with blank cells (2.1.302 under
                        // tmux-256color), so more blanks than typed is not a
                        // different draft; fewer means typed spaces are missing.
                        if screen == nil, let width = claudeCellWidth(raw[...]), width != claudeColumns {
                            // A bare prompt's separator is outside the draft.
                            let payload = offset == 0 && chunk.isEmpty
                                ? raw.drop(while: \.isWhitespace).dropFirst(2) : raw[...]
                            let padding = payload.reversed().prefix(while: { $0 == " " }).count
                            guard padding >= remaining.prefix(while: { $0 == " " }).count else { return .unavailable }
                        }
                    } else if !remaining.isEmpty, !chunks[offset + 1].isEmpty,
                              !provesClaudeWrap(after: row, continuing: remaining) {
                        // A short row with space for the continuation cannot
                        // attest to a soft wrap.
                        return .unavailable
                    }
                }
            }
            return remaining.isEmpty ? .present : mismatch
        }
        if !literalImagePathsOnly, let images {
            // Compact comparison finds candidate markers. Each rendering
            // must also match the captured rows and their wrap boundaries.
            if images.claudeRenderedText(matching: compactDraft, ignoringWhitespace: true, verifying: {
                draftPresence(matching: $0.trimmingCharacters(in: .whitespaces)) == .present
            }) != nil {
                return .present
            }
            // An incomplete or changed image draft is not departure.
            if requiresClaudeImageMarkers || compactDraft.contains("[Image#") { return .unavailable }
        }
        return draftPresence(matching: text)
    }

    /// Title and preview use only, never send evidence: whether the cursor
    /// row names nothing the user wrote. Plain text recognizes a bare prompt
    /// glyph and Codex's placeholder literal. With styled evidence for that
    /// same row (`screen`, or SGR retained in `visibleText` plus `cursorRow`)
    /// any text the provider paints DIM after the glyph counts too, whatever
    /// wording this release uses. Claude repaints the first glyph as its
    /// software cursor, so only the rest must be DIM. Typed drafts are never
    /// DIM. The send-safety paths above deliberately keep refusing an unstyled
    /// literal; never route a send decision through here.
    public static func isPlaceholderTitleLine(provider: String, line: String, visibleText: String? = nil,
                                              cursorRow: Int? = nil, screen: TerminalScreenEvidence? = nil) -> Bool {
        func particle(_ scalar: Unicode.Scalar) -> Bool { (0x2800...0x28ff).contains(scalar.value) }
        func body(_ scalars: [Unicode.Scalar]) -> Substring {
            // Particles sit in padding and over spaces; whitespace runs are layout.
            let words = String(String.UnicodeScalarView(scalars.map { particle($0) ? " " : $0 }))
                .split(whereSeparator: \.isWhitespace)
            var body = Substring(words.joined(separator: " "))
            if let marker = body.first, marker == "›" || marker == "❯" || (provider == "codex" && marker == "»") {
                body = body.dropFirst().drop(while: \.isWhitespace)
            }
            return body
        }
        var plainBody = body(Array(line.unicodeScalars))
        if plainBody.isEmpty { return true }
        if provider == "codex", plainBody == "Ask Codex to do anything" { return true }
        guard provider == "codex" || provider == "claude" else { return false }
        var rows: [[(scalar: Unicode.Scalar, dim: Bool, inverse: Bool)]]?
        let row: Int?
        if let screen {
            rows = screen.styledRows
            row = screen.cursorRow
        } else if let visibleText, visibleText.utf8.count <= 65_536 {
            rows = dimStyledRows(visibleText)
            row = cursorRow
        } else {
            rows = nil
            row = nil
        }
        if provider == "claude" {
            let capturedLines = rows?.map { String(String.UnicodeScalarView($0.map(\.scalar))) }
                ?? visibleText.flatMap { $0.utf8.count <= 65_536 ? plain($0)?.components(separatedBy: "\n") : nil }
            if let capturedLines, let sidebar = ClaudeDiffSidebar.forComposer(rows: capturedLines, screen: rows == nil ? nil : screen,
                                                                             cursorRow: row, cursorLine: line) {
                plainBody = body(Array(sidebar.removing(from: line, matching: capturedLines, at: row).unicodeScalars))
                if plainBody.isEmpty { return true }
                rows = rows.map { sidebar.removing(from: $0) }
            }
        }
        // Only the row the line came from may vouch for it.
        guard let rows, let row, rows.indices.contains(row),
              body(rows[row].map(\.scalar)).filter({ !$0.isWhitespace }) == plainBody.filter({ !$0.isWhitespace })
        else { return false }
        var cells = rows[row].drop(while: { $0.scalar.properties.isWhitespace || particle($0.scalar) })
        if let first = cells.first?.scalar, isPromptMarker(first, provider: provider) { cells = cells.dropFirst() }
        var glyphs = cells.filter { !$0.scalar.properties.isWhitespace && !particle($0.scalar) }
        if provider == "claude", let first = String(String.UnicodeScalarView(glyphs.map(\.scalar))).first {
            glyphs.removeFirst(first.unicodeScalars.count)
        }
        return !glyphs.isEmpty && glyphs.allSatisfy(\.dim)
    }

    /// Cells Claude keeps free at a composer row's right edge: 2.1.302 wraps a
    /// word, or splits a long one, once the row (with its two-cell prompt or
    /// indent) would pass `columns - 2`, at 36, 54, 56 and 100 columns alike,
    /// and parks its caret there. A wrap proof allows this gutter; a TUI that
    /// fills the row still proves.
    private static let claudeRightGutter = 2

    /// Within four cells of the capture's widest row: tmux keeps each row's
    /// trailing blanks, and the TUIs reserve up to a gutter at the right.
    private static func reachesRightEdge(_ rows: [String], row: Int, within margin: Int = 4) -> Bool {
        guard rows.indices.contains(row), let width = rows.map(\.count).max() else { return false }
        var content = Substring(rows[row])
        while content.last?.isWhitespace == true { content = content.dropLast() }
        return content.count >= width - margin
    }

    /// Use known cell widths for a tmux wrap. Complex or width-ambiguous
    /// glyphs cannot establish the boundary without a native grid.
    private static func claudeCellWidth(_ row: Substring) -> Int? {
        var width = 0
        for scalar in row.unicodeScalars {
            switch scalar.value {
            case 32...126, 0x00a0, 0x276f: width += 1
            case 0x4e00...0x9fff: width += 2
            default: return nil
            }
        }
        return width
    }

    private static func claudeDialogRefusal(rawLines: [String], lines: [String], start: Int?,
                                            cursorRow: Int, separator: Int?, customFooter: Bool) -> Safety? {
        let upperRule: Int? = start.flatMap { start in
            guard let separator, start > 0, rawLines[start - 1].hasPrefix("─"), rawLines[separator].hasPrefix("─"),
                  lines[start - 1] == lines[separator], AgentPromptScreens.isRule(lines[separator]) else { return nil }
            return start - 1
        }
        if let start {
            let above = rawLines[..<(upperRule ?? start)]
            if (separator == nil && AgentPromptGrammar.hasClaudeDialogEvidence(in: rawLines[...], allowPartial: false)) ||
                AgentPromptGrammar.hasClaudeDialogEvidence(in: above, allowPartial: false) ||
                AgentPromptGrammar.hasClaudeDialogEvidence(in: rawLines[(cursorRow + 1)...], allowPartial: true) {
                return .unavailable
            }
            // The safety-check title can arrive directly against the upper
            // rule while the panel's option rows are still being redrawn.
            if upperRule != nil, let last = above.last,
               AgentPromptGrammar.isClaudeSafetyCheckTitle(AgentPromptScreens.trimmed(last)) { return .unavailable }
        } else if AgentPromptGrammar.hasClaudeDialogEvidence(in: rawLines[...], allowPartial: true) {
            return .unavailable
        }
        // The prompt reader drops controls and converts tabs. A custom
        // footer cannot authorize input if the two views may disagree.
        if customFooter, rawLines.contains(where: { row in
            row.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) }
        }) { return .unavailable }
        // Retain 24 rows above the upper rule for the cursor-aware reader.
        // The full-screen check already covered dialog rows above this window.
        let windowStart = max(0, (start ?? cursorRow) - 25)
        let window = rawLines[windowStart...].map(AgentPromptGrammar.trimmingTrailingPadding)
        let text = window.joined(separator: "\n")
        guard !text.isEmpty, text.utf8.count <= 16_384, lines[cursorRow].utf8.count <= 2_048 else { return .unavailable }
        // The legacy parser can mistake the live numbered draft for an option
        // under a transcript question. A proven composer rule separates them.
        let legacyText = upperRule.map { window[($0 - windowStart)...].joined(separator: "\n") }
        guard AgentPromptGrammar.observeClaude(text, cursor: lines[cursorRow], legacyText: legacyText)?.blocksComposer == true else { return nil }
        return customFooter ? .unavailable : .blocked
    }

    private static let codexFooterIndicators = #"(?: +(?:100|[1-9]?[0-9])% context left)?(?: +⚠ [0-9]{1,4}(?: warnings?)? · f2(?: to view)?)?"#

    private static func claudeFooter(_ rawLines: [String], in lines: ArraySlice<String>, start: Int?,
                                    checkingShellCommand: Bool = false) -> (separator: Int, custom: Bool, vetoed: Bool)? {
        guard let last = lines.lastIndex(where: { !$0.isEmpty }),
              let separator = lines[..<last].suffix(8).lastIndex(where: { $0.count >= 3 && $0.allSatisfy { "─━-".contains($0) } }) else { return nil }
        // Equal rules in column zero prove the pane edge for a clipped hint.
        let rule = lines[separator]
        let boxed = start.map { start in
            start > 0 && AgentPromptScreens.isRule(rule) &&
                rawLines[start - 1].hasPrefix("─") && rawLines[separator].hasPrefix("─") &&
                AgentPromptScreens.trimmed(rawLines[start - 1]) == rule &&
                reachesRightEdge(rawLines, row: separator)
        } ?? false
        let clippedAt = boxed && last == separator + 1 ? rule.count : nil
        let stockEnd = isClaudeFooterLine(rawLines, row: last, stockOnly: true, clippedAt: clippedAt)
        guard stockEnd || isClaudeFooterLine(rawLines, row: last, stockOnly: false) else { return nil }
        let below = (separator + 1)...last
        let custom = !stockEnd || !below.dropLast().allSatisfy { isClaudeFooterLine(rawLines, row: $0, stockOnly: true) }
        guard custom else { return below.count <= 4 ? (separator, false, false) : nil }
        // A divider typed under the prompt is indented.
        guard boxed else { return (separator, true, true) }
        let shellHint = !checkingShellCommand &&
            AgentPromptScreens.collapse(lines[below].joined(separator: " ")).contains("! for shell mode")
        return (separator, true, shellHint)
    }

    /// Claude Code 2.1.302 puts the permission mode and optional idle hints
    /// at the left, with effort/Ultracode at the right. Typing hides the idle
    /// hints. Only these provider-owned labels bound the input, never an
    /// arbitrary line below the rule.
    private static func isClaudeFooterLine(_ rawLines: [String], row: Int, stockOnly: Bool, clippedAt: Int? = nil) -> Bool {
        var line = AgentPromptScreens.trimmed(rawLines[row])
        if line.isEmpty || line.hasPrefix("ctx:") ||
            (line.hasPrefix("⏵") && line.contains("shift+tab")) || line == "? for shortcuts" ||
            line.range(of: #"^ctrl\+g to edit in [A-Za-z0-9 ._-]{1,64}$"#, options: .regularExpression) != nil { return true }
        let mode = #"(?:⏸ (?:manual|plan) mode|⏵⏵ (?:accept edits|bypass permissions|don't ask|auto mode))(?: on)?"#
        // Narrow panes elide the stock hint two cells before the rule ends.
        // Match only a recognizable prefix after Claude's permission mode.
        if let clippedAt, line.hasSuffix("…"),
           ((clippedAt - 2)...clippedAt).contains(AgentPromptGrammar.trimmingTrailingPadding(rawLines[row]).count),
           let prefix = line.range(of: "^" + mode + " · ", options: .regularExpression) {
            let hint = line[prefix.upperBound...].dropLast()
            if hint.hasPrefix("? for"), "? for shortcuts".dropLast().hasPrefix(hint) { return true }
            if hint.hasPrefix("esc to"), "esc to interrupt".dropLast().hasPrefix(hint) { return true }
        }
        // A phone can clip the final hint to "← for …" at the pane edge.
        let agentHint = "← for agents"
        if !stockOnly, line.hasSuffix("…"), let arrow = line.range(of: "← for ", options: .backwards),
           agentHint.dropLast().hasPrefix(line[arrow.lowerBound...].dropLast()),
           line[..<arrow.lowerBound].range(of: "^" + mode + #" · (?:\? for shortcuts · )?$"#,
                                         options: .regularExpression) != nil,
           reachesRightEdge(rawLines, row: row, within: 2) {
            line.replaceSubrange(arrow.lowerBound..., with: agentHint)
        }
        // A running turn replaces the shortcut hint with "esc to interrupt"
        // (2.1.302), which is when a submitted image draft must prove departure.
        let shortcuts = #"\? for shortcuts(?: · ← for agents)?"#
        let hints = stockOnly ? "(?:\(shortcuts)|esc to interrupt)" : "(?:\(shortcuts)|← for agents|esc to interrupt)"
        let effort = #"(?:○ low|◐ medium|● high|◉ xhigh|◈ max|effort: (?:low|medium|high|xhigh|max))(?: · ultracode)? · /effort"#
        return line.range(of: "^(?:(?:" + mode + ")(?: · " + hints + ")?|" + hints + ")(?: +" + effort + ")?$|^" + effort + "$",
            options: .regularExpression) != nil
    }

    private static func isCodexQueueFooter(_ line: String) -> Bool {
        line.range(of: "^tab to queue message" + codexFooterIndicators + "$", options: .regularExpression) != nil
    }

    /// Codex's bottom hint row: "? for shortcuts" while idle, the queue hint
    /// while typing during a turn, or nothing; then the context and warning
    /// indicators it right-aligns. Typing clears the hint but keeps them.
    private static func isCodexHintLine(_ line: String) -> Bool {
        !line.isEmpty && (" " + line).range(of: "^(?: \\? for shortcuts| tab to queue message)?" + codexFooterIndicators + "$",
            options: .regularExpression) != nil
    }

    /// Codex bottom-anchors its footer below the composer's blank padding row:
    /// a recognized hint row, optionally under one user-configured status
    /// line (items joined by " · "), or a lone model-led status line (older
    /// releases, or a hint row that typing emptied). Nil when the bottom rows
    /// are not that footer.
    private static func codexFooterStart(_ lines: [String]) -> Int? {
        guard let last = lines.lastIndex(where: { !$0.isEmpty }) else { return nil }
        if isCodexHintLine(lines[last]) {
            if last >= 2, lines[last - 1].contains(" · "), lines[last - 2].isEmpty { return last - 1 }
            return last
        }
        if lines[last].range(of: #"^(?:gpt-|codex-|o[1-9])\S*.* · .+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return last
        }
        return nil
    }

    private static func plain(_ value: String) -> String? {
        let stripped = value
            .replacingOccurrences(of: "\u{1b}\\][^\u{7}\u{1b}]*(?:\u{7}|\u{1b}\\\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "")
        return stripped.contains("\u{1b}") ? nil : stripped
    }
}
