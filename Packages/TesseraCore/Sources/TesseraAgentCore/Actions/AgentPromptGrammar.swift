import Foundation

/// What a live provider prompt asks for. Every kind is read from the exact
/// terminal screen; transcript records never become one.
public enum AgentPromptKind: String, Codable, Sendable {
    /// An approval menu: run a command, write a file, leave plan mode.
    case permission
    /// A single-choice question (Claude/Kimi AskUserQuestion, Codex
    /// request_user_input and its async panel).
    case question
    /// A question whose options are check boxes.
    case multiSelect
    /// "Ready to submit your answers?" after a multi-question flow.
    case review
    /// A question that takes only typed text.
    case textEntry
    /// Codex's collapsed async summary: questions wait while the turn keeps
    /// working. It never blocks the composer.
    case deferred
}

public enum AgentPromptOptionRole: String, Codable, Sendable {
    case choice
    /// The row that takes typed text ("Type something.", "Other", "None of the above").
    case freeform
    /// Claude's "Chat about this": declines the questions and returns to the composer.
    case chat
}

public enum AgentPromptControlKind: String, Codable, Sendable, CaseIterable {
    /// Expand Codex's collapsed async questions (Shift+←).
    case open
    /// Leave a multi-select question (Claude's "Next" row, Kimi's Tab).
    case next
    /// Skip the current async question (Codex, Ctrl+]).
    case skip
    /// Dismiss the question dialog (Esc) where the TUI advertises it.
    case cancel
}

public struct AgentPromptControl: Equatable, Codable, Sendable {
    public let kind: AgentPromptControlKind
    public let label: String
    public let isSelected: Bool
    public init(kind: AgentPromptControlKind, label: String, isSelected: Bool = false) {
        self.kind = kind; self.label = String(label.prefix(128)); self.isSelected = isSelected
    }
}

/// How the answer planner reaches a question's text field.
public enum AgentPromptTextFocus: String, Codable, Sendable {
    /// The field already has focus: a text-only question.
    case focused
    /// The freeform option's own key opens its inline field.
    case optionKey
    /// Select the freeform option with the arrow keys, then Tab opens its
    /// notes (Codex request_user_input; its digits submit immediately).
    case selectThenTab
}

/// The text field that has focus right now.
public struct AgentPromptEntry: Equatable, Codable, Sendable {
    /// The option whose inline field has focus; nil for a text-only question.
    public let optionID: String?
    /// What the field shows; empty while it shows its placeholder.
    public let text: String
    public init(optionID: String?, text: String) {
        self.optionID = optionID; self.text = String(text.prefix(2_048))
    }
}

/// Canonical, provider-pinned prompt observation. Macros are opaque terminal
/// response bytes expressed as bounded UTF-8 text; clients must not infer them
/// from a display label.
public struct AgentPromptMacroOption: Equatable, Codable, Sendable {
    public let id: String
    public let label: String
    public let responseMacro: String
    /// The row carries the TUI's selection marker.
    public let isDefault: Bool
    public let detail: String?
    public let role: AgentPromptOptionRole
    /// Check-box state of a multi-select row; nil for other rows.
    public let isChecked: Bool?
    /// Typed text can answer through this row.
    public let acceptsText: Bool

    /// The characters of a detail an option keeps.
    static let detailBound = 1_024

    public init?(id: String, label: String, responseMacro: String, isDefault: Bool, detail: String? = nil,
                 role: AgentPromptOptionRole = .choice, isChecked: Bool? = nil, acceptsText: Bool = false) {
        guard !id.isEmpty, id.utf8.count <= 64, !label.isEmpty, label.utf8.count <= 512,
              !responseMacro.isEmpty, responseMacro.utf8.count <= 64 else { return nil }
        self.id = id; self.label = label; self.responseMacro = responseMacro; self.isDefault = isDefault
        self.detail = detail.map { String($0.prefix(Self.detailBound)) }.flatMap { $0.isEmpty ? nil : $0 }
        self.role = role; self.isChecked = isChecked; self.acceptsText = acceptsText
    }

    private enum CodingKeys: String, CodingKey { case id, label, responseMacro, isDefault, detail, role, isChecked, acceptsText }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let option = Self(id: try values.decode(String.self, forKey: .id),
                                label: try values.decode(String.self, forKey: .label),
                                responseMacro: try values.decode(String.self, forKey: .responseMacro),
                                isDefault: try values.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false,
                                detail: try values.decodeIfPresent(String.self, forKey: .detail),
                                role: try values.decodeIfPresent(AgentPromptOptionRole.self, forKey: .role) ?? .choice,
                                isChecked: try values.decodeIfPresent(Bool.self, forKey: .isChecked),
                                acceptsText: try values.decodeIfPresent(Bool.self, forKey: .acceptsText) ?? false)
        else { throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "invalid prompt option") }
        self = option
    }
}

public struct AgentPromptObservationRequest: Equatable, Codable, Sendable {
    public let providerID: AgentProviderID
    public let visibleText: String
    public let currentCursorLine: String?
    public init?(providerID: AgentProviderID, visibleText: String, currentCursorLine: String?) {
        guard !visibleText.isEmpty, visibleText.utf8.count <= 16_384,
              currentCursorLine.map({ $0.utf8.count <= 2_048 }) ?? true else { return nil }
        self.providerID = providerID; self.visibleText = visibleText; self.currentCursorLine = currentCursorLine
    }
}

public struct AgentPromptObservationResult: Equatable, Codable, Sendable {
    /// Selection-neutral identity of the exact screen the person answers.
    public let signature: String
    public let options: [AgentPromptMacroOption]
    public let kind: AgentPromptKind
    /// The question across its own answer steps: unchanged by the selection
    /// marker, check boxes and the text being typed into it.
    public let identity: String
    /// What tells this question from one with the same words beside it, as
    /// `key=value` parts: its tab, its chip, "Question n/m". A part whose row
    /// is off screen is left out, which says nothing either way.
    public let placement: String?
    /// The agent is stopped until this prompt is answered.
    public let isBlocking: Bool
    public let title: String?
    public let question: String?
    public let detail: String?
    /// "1 of 2", "Question 1/1", or the question tabs.
    public let progress: String?
    public let controls: [AgentPromptControl]
    public let entry: AgentPromptEntry?
    public let textFocus: AgentPromptTextFocus?
    /// Codex's collapsed async summary: how many questions wait.
    public let pendingCount: Int?
    /// The screen shows the dialog's options without its question, which
    /// scrolled off a pane shorter than the dialog.
    public let isCropped: Bool

    public init?(signature: String, options: [AgentPromptMacroOption], kind: AgentPromptKind = .permission,
                 identity: String? = nil, isBlocking: Bool = true, title: String? = nil, question: String? = nil,
                 detail: String? = nil, progress: String? = nil, controls: [AgentPromptControl] = [],
                 entry: AgentPromptEntry? = nil, textFocus: AgentPromptTextFocus? = nil, pendingCount: Int? = nil,
                 isCropped: Bool = false, placement: String? = nil) {
        guard !signature.isEmpty, signature.utf8.count <= 1_024, options.count <= 9,
              !options.isEmpty || kind == .textEntry || kind == .deferred else { return nil }
        self.signature = signature; self.options = options; self.kind = kind
        self.identity = String((identity ?? signature).prefix(1_024))
        self.placement = Self.placement(Self.placementParts(placement))
        self.isBlocking = isBlocking
        func bounded(_ value: String?, _ limit: Int) -> String? {
            value.map { String($0.prefix(limit)) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        self.title = bounded(title, 512); self.question = bounded(question, 2_048)
        self.detail = bounded(detail, 8_192); self.progress = bounded(progress, 256)
        self.controls = controls; self.entry = entry; self.textFocus = textFocus; self.pendingCount = pendingCount
        self.isCropped = isCropped
    }

    private enum CodingKeys: String, CodingKey {
        case signature, options, kind, identity, isBlocking, title, question, detail, progress, controls, entry, textFocus, pendingCount
        case isCropped, placement
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let result = Self(
            signature: try values.decode(String.self, forKey: .signature),
            options: try values.decode([AgentPromptMacroOption].self, forKey: .options),
            kind: try values.decodeIfPresent(AgentPromptKind.self, forKey: .kind) ?? .permission,
            identity: try values.decodeIfPresent(String.self, forKey: .identity),
            isBlocking: try values.decodeIfPresent(Bool.self, forKey: .isBlocking) ?? true,
            title: try values.decodeIfPresent(String.self, forKey: .title),
            question: try values.decodeIfPresent(String.self, forKey: .question),
            detail: try values.decodeIfPresent(String.self, forKey: .detail),
            progress: try values.decodeIfPresent(String.self, forKey: .progress),
            controls: try values.decodeIfPresent([AgentPromptControl].self, forKey: .controls) ?? [],
            entry: try values.decodeIfPresent(AgentPromptEntry.self, forKey: .entry),
            textFocus: try values.decodeIfPresent(AgentPromptTextFocus.self, forKey: .textFocus),
            pendingCount: try values.decodeIfPresent(Int.self, forKey: .pendingCount),
            isCropped: try values.decodeIfPresent(Bool.self, forKey: .isCropped) ?? false,
            placement: try values.decodeIfPresent(String.self, forKey: .placement)
        ) else { throw DecodingError.dataCorruptedError(forKey: .signature, in: values, debugDescription: "invalid prompt") }
        self = result
    }

    /// The same question as one shown with `identity` at `placement`: only
    /// the parts both screens show are compared.
    public func isSameQuestion(identity: String, placement: String?) -> Bool {
        guard self.identity == identity else { return false }
        let other = Self.placementParts(placement)
        return Self.placementParts(self.placement).allSatisfy { key, value in other[key].map { $0 == value } ?? true }
    }

    /// `placement` with the parts `newer` shows replaced: what the screen
    /// last showed of each.
    public static func placement(_ older: String?, updatedBy newer: String?) -> String? {
        placement(placementParts(older).merging(placementParts(newer)) { $1 })
    }

    /// Each part is bounded on its own, so a long one keeps the others whole.
    static func placement(_ parts: [String: String]) -> String? {
        let bounded = parts.keys.sorted().prefix(16).map { key in
            "\(AgentPromptScreens.compact([key], limit: 64))=\(AgentPromptScreens.compact([parts[key]!], limit: 128))"
        }
        return bounded.isEmpty ? nil : bounded.joined(separator: "\u{1f}")
    }

    static func placementParts(_ placement: String?) -> [String: String] {
        var parts: [String: String] = [:]
        for part in placement?.split(separator: "\u{1f}") ?? [] {
            guard let equals = part.firstIndex(of: "=") else { continue }
            parts[String(part[..<equals])] = String(part[part.index(after: equals)...])
        }
        return parts
    }

    public var selectedOptionID: String? { options.first(where: \.isDefault)?.id }
    public var freeformOption: AgentPromptMacroOption? { options.first(where: \.acceptsText) }
    /// The composer is replaced by this prompt; typing would land in it.
    public var blocksComposer: Bool { kind != .deferred }
}

public enum AgentPromptGrammar {
    public static func actionToken(for signature: String) -> AgentActionToken {
        // This is a display identity, never permission to send input. Native
        // adapters still verify the complete fresh signature before answering.
        let hash = signature.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return AgentActionToken("live-prompt-\(String(hash, radix: 16))")!
    }

    /// Reads the provider's live prompt from the bottom of the exact screen.
    ///
    /// Every structural parser is anchored at the screen's last rows: a TUI
    /// dialog replaces the composer there, while a menu merely printed as
    /// output sits above a composer or status line and is never actionable.
    /// Cursor-owned numbered menus remain a fallback for approval screens the
    /// structural parsers do not know.
    ///
    /// `allowingCroppedTop` also reads a Claude question whose options start
    /// the screen, its question scrolled off a short pane (`isCropped`). Such
    /// a screen never raises a prompt by itself; it continues one already
    /// known (`AgentCenterRuntime.observeLivePrompt`), and its own signature
    /// lets an answer to that prompt verify the screen it writes to.
    public static func observe(_ request: AgentPromptObservationRequest,
                               allowingCroppedTop: Bool = false) -> AgentPromptObservationResult? {
        switch request.providerID {
        case .claude:
            // Codable requests can arrive through the ABI without using init.
            guard !request.visibleText.isEmpty, request.visibleText.utf8.count <= 16_384,
                  request.currentCursorLine.map({ $0.utf8.count <= 2_048 }) ?? true else { return nil }
            let plain = withoutEscapes(request.visibleText)
            let captured = plain.components(separatedBy: "\n")
            // A Claude dialog replaces the composer, so a screen with a rule
            // crossing the divider holds no dialog to read: keep it whole.
            let sidebar = ClaudeDiffSidebar(rows: captured).flatMap { $0.hasCrossingRule ? nil : $0 }
            let text = sidebar?.removing(from: captured).joined(separator: "\n") ?? plain
            let line = request.currentCursorLine.map { withoutEscapes($0) }
            guard let sidebar else {
                return observeClaude(text, cursor: line, styled: request.visibleText, allowingCroppedTop: allowingCroppedTop)
            }
            // The legacy cursor reader scans down from a blocking row. Keep it
            // above Claude's composer, and only for a cursor on a cut row, so a
            // cut transcript row can never pair with a draft's numbered lines.
            let cursor = line.flatMap { sidebar.cuts(cursorLine: $0, in: captured, at: nil)
                ? sidebar.removing(from: $0, matching: captured) : nil }
            let legacyText = captured.indices.prefix(sidebar.composerStart)
                .map { index in sidebar.rowLimits[index].map { limit in String(captured[index].unicodeScalars.prefix(limit)) } ?? captured[index] }
                .joined(separator: "\n")
            return observeClaude(text, cursor: cursor, styled: request.visibleText, styledRowLimits: sidebar.rowLimits,
                                 allowingCroppedTop: allowingCroppedTop, legacyText: legacyText)
        case .codex:
            let rows = screenRows(request.visibleText)
            return AgentPromptScreens.codexRequestUserInput(rows)
                ?? AgentPromptScreens.codexAsyncPanel(rows)
                ?? AgentPromptScreens.codexDeferred(rows)
                ?? legacyObserve(provider: .codex, visibleText: request.visibleText, currentCursorLine: request.currentCursorLine)
        case .kimi: return AgentPromptScreens.kimi(screenRows(request.visibleText))
        default: return nil
        }
    }

    /// Reads Claude's transcript after the caller has separated any sidebar.
    static func observeClaude(_ text: String, cursor: String?, styled: String? = nil, styledRowLimits: [Int?]? = nil,
                              allowingCroppedTop: Bool = false, legacyText: String? = nil) -> AgentPromptObservationResult? {
        AgentPromptScreens.claude(screenRows(text), styled: styled, styledRowLimits: styledRowLimits,
                                  allowsCroppedTop: allowingCroppedTop)
            ?? legacyObserve(provider: .claude, visibleText: legacyText ?? text, currentCursorLine: cursor)
    }

    /// Above a retained composer, a numbered row needs its own dialog header
    /// or controls. A transcript row breaks the association in either direction.
    /// Below the draft, a partial header or full key hint can be the first
    /// visible evidence of a panel during redraw.
    static func hasClaudeDialogEvidence(in rows: ArraySlice<String>, allowPartial: Bool) -> Bool {
        var pendingHeader: String?
        var hasOptions = false
        for index in rows.indices {
            let raw = rows[index]
            let row = AgentPromptScreens.trimmed(raw)
            if let first = row.first, "⎿●⏺".contains(first) {
                pendingHeader = nil
                hasOptions = false
                continue
            }
            if isClaudeNumberedOption(row) {
                if pendingHeader != nil || (hasOptions && row.lowercased().hasSuffix(" no (esc)")) { return true }
                hasOptions = true
                continue
            }
            if isClaudeDialogHeader(row) {
                if allowPartial { return true }
                pendingHeader = row
                hasOptions = false
                continue
            }
            if row.hasPrefix("─"), AgentPromptScreens.isRule(row) {
                pendingHeader = nil
                continue // An inner rule can separate the options from their controls.
            }
            if row.isEmpty || row == "Next" { continue }
            if allowPartial || hasOptions {
                let next = index + 1 < rows.endIndex ? AgentPromptScreens.trimmed(rows[index + 1]) : ""
                if hasClaudeDialogHint(startingIn: row, then: next) ||
                    (hasOptions && claudeShortDialogHint.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)) != nil) {
                    return true
                }
            }
            if !raw.hasPrefix("    ") { hasOptions = false }
            let startsPrompt = row.first == "❯" && (row.dropFirst().first?.isWhitespace ?? true)
            // A complete question expects options next. An unfinished
            // question or tab title can still have a line of prompt text.
            if startsPrompt || pendingHeader?.hasSuffix("?") == true { pendingHeader = nil }
        }
        return false
    }

    private static func isClaudeDialogHeader(_ row: String) -> Bool {
        let header = row.hasPrefix("│ ") ? AgentPromptScreens.trimmed(String(row.dropFirst())) : row
        let lower = header.lowercased()
        return lower.hasPrefix("do you want to ") || lower.hasPrefix("would you like to ") ||
            lower == "exit plan mode?" || isClaudeSafetyCheckTitle(lower) ||
            lower == "review your answers" || lower == "ready to submit your answers?" ||
            header.contains("☐") || header.contains("☒")
    }

    static func isClaudeSafetyCheckTitle(_ row: String) -> Bool {
        let lower = row.lowercased()
        return lower == "quick safety check:" || lower == "quick safety check"
    }

    private static func isClaudeNumberedOption(_ row: String) -> Bool {
        let option = row.first.map { "❯›".contains($0) } == true ? row.dropFirst().drop(while: \.isWhitespace) : row[...]
        let digits = option.prefix { $0.isASCII && $0.isNumber }
        let suffix = option.dropFirst(digits.count)
        return !digits.isEmpty && suffix.first == "." && (suffix.dropFirst().first?.isWhitespace ?? true)
    }

    private static func hasClaudeDialogHint(startingIn row: String, then next: String) -> Bool {
        let pair = row + "\n" + next
        guard let match = claudeDialogHint.firstMatch(in: pair, range: NSRange(pair.startIndex..., in: pair)) else { return false }
        return match.range.location < row.utf16.count
    }

    private static let claudeDialogHint: NSRegularExpression = {
        let gap = #"(?:\h+|\h*\n\h*)"#
        let hints = [
            "enter\(gap)to\(gap)select",
            "esc\(gap)to\(gap)(?:cancel|exit)",
            "tab\(gap)to\(gap)amend",
            "(?:(?:↑/↓|tab/arrow keys|arrow keys)\(gap))?to\(gap)navigate"
        ]
        return try! NSRegularExpression(
            pattern: #"(?i)(?:^|·\h*)(?:\#(hints.joined(separator: "|")))\b"#
        )
    }()

    private static let claudeShortDialogHint = try! NSRegularExpression(
        pattern: #"(?i)(?:^|·\h*)(?:↑/↓|tab|\(esc\))(?=\h*(?:$|·))"#
    )

    /// A pane capture as an observation request carries it: no escape
    /// sequences but the cells' backgrounds, and the bottom whole rows within
    /// `limit` UTF-8 bytes. Both platforms capture tmux panes with
    /// `capture-pane -e` (composer evidence reads DIM), so SGR and OSC 8 links
    /// arrive in the text, and they can outweigh the cells they style; bound
    /// the rows after removing them. Claude marks its current question tab
    /// only by its background (`withoutEscapes(_:keepingBackgrounds:)`).
    public static func promptText(fromCapture capture: String, limit: Int = 16_384) -> String {
        var kept: [Substring] = []
        var bytes = 0
        for row in withoutEscapes(capture, keepingBackgrounds: true).split(separator: "\n", omittingEmptySubsequences: false).reversed() {
            let cost = row.utf8.count + (kept.isEmpty ? 0 : 1)
            guard bytes + cost <= limit else { break }
            kept.append(row)
            bytes += cost
        }
        return kept.reversed().joined(separator: "\n")
    }

    /// Removes CSI, OSC/DCS strings and two-byte escapes; their bytes occupy
    /// no cells, and ESC alone would leave their parameters behind as text. A
    /// sequence broken by a newline ends there, keeping the row structure.
    /// `keepingBackgrounds` keeps one style, each cell's background and
    /// reverse video, as `ESC[0;…m` where it changes and `ESC[0m` before a
    /// row ends in one: every row then reads alone, as bounding keeps only
    /// the bottom ones.
    static func withoutEscapes(_ value: String, keepingBackgrounds: Bool = false) -> String {
        guard value.unicodeScalars.contains("\u{1b}") else { return value }
        var result = String.UnicodeScalarView()
        var written: String?
        func write(_ background: String?) {
            guard background != written else { return }
            result.append(contentsOf: "\u{1b}[0\(background.map { ";" + $0 } ?? "")m".unicodeScalars)
            written = background
        }
        cells(value, readingBackgrounds: keepingBackgrounds) { scalar, background in
            if keepingBackgrounds { write(scalar == "\n" ? nil : background) }
            result.append(scalar)
            return true
        }
        if keepingBackgrounds { write(nil) }
        return String(result)
    }

    /// The text of one row in runs of one background, as `cells` reads them.
    static func backgroundRuns(_ value: String, row: Int, scalarLimit: Int? = nil) -> [(text: String, background: String?)] {
        var runs: [(text: String, background: String?)] = []
        var current = 0
        var remaining = scalarLimit
        cells(value) { scalar, background in
            if scalar == "\n" { current += 1; return current <= row }
            guard current == row else { return true }
            // End the styled row at the same cut as its plain twin. The
            // original escapes still supply the background of retained cells,
            // including SGR state carried across rows in a tmux capture.
            if let count = remaining {
                guard count > 0 else { return false }
                remaining = count - 1
            }
            if let last = runs.last, last.background == background {
                runs[runs.count - 1].text.unicodeScalars.append(scalar)
            } else {
                runs.append((String(scalar), background))
            }
            return remaining != 0
        }
        return runs
    }

    /// Each scalar a capture shows, escapes skipped, with its background:
    /// nil for the terminal's own, else its SGR parameters ("48;5;153",
    /// "7;44"). A background lasts past a newline, as tmux captures it.
    /// Reading stops when `visit` returns false.
    static func cells(_ value: String, readingBackgrounds: Bool = true, _ visit: (Unicode.Scalar, String?) -> Bool) {
        let scalars = value.unicodeScalars
        let end = scalars.endIndex
        var color: String?
        var reverse = false
        var background: String?
        var index = scalars.startIndex
        while index < end {
            let scalar = scalars[index]
            scalars.formIndex(after: &index)
            guard scalar == "\u{1b}" else {
                guard visit(scalar, background) else { return }
                continue
            }
            guard index < end else { break }
            let kind = scalars[index]
            scalars.formIndex(after: &index)
            switch kind {
            case "[":
                let start = index
                while index < end, (0x20...0x3f).contains(scalars[index].value) { scalars.formIndex(after: &index) }
                if index < end, (0x40...0x7e).contains(scalars[index].value) {
                    if readingBackgrounds, scalars[index] == "m" {
                        selectGraphicRendition(String(scalars[start..<index]), color: &color, reverse: &reverse)
                        background = reverse ? ["7", color].compactMap { $0 }.joined(separator: ";") : color
                    }
                    scalars.formIndex(after: &index)
                }
            case "]", "P", "X", "^", "_":
                // Ends at BEL or ST (`ESC \`); another ESC starts a new sequence.
                while index < end, scalars[index] != "\n" {
                    if scalars[index] == "\u{7}" { scalars.formIndex(after: &index); break }
                    if scalars[index] == "\u{1b}" {
                        let next = scalars.index(after: index)
                        if next < end, scalars[next] == "\\" { index = scalars.index(after: next) }
                        break
                    }
                    scalars.formIndex(after: &index)
                }
            default:
                // `ESC ( B` designates a character set; `ESC 7` and `ESC =` stand alone.
                if (0x20...0x2f).contains(kind.value) {
                    while index < end, (0x20...0x2f).contains(scalars[index].value) { scalars.formIndex(after: &index) }
                    if index < end, (0x30...0x7e).contains(scalars[index].value) { scalars.formIndex(after: &index) }
                } else if !(0x30...0x7e).contains(kind.value) {
                    // Not an escape: keep the newline, glyph or ESC that follows.
                    scalars.formIndex(before: &index)
                }
            }
        }
    }

    /// The background and reverse video an SGR sequence leaves; every other
    /// style is skipped, extended colours with their arguments.
    private static func selectGraphicRendition(_ parameters: String, color: inout String?, reverse: inout Bool) {
        guard parameters.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ";" || $0 == ":") }) else { return }
        func extended(_ values: ArraySlice<Substring>) -> String? {
            let numbers = values.compactMap { Int($0) }
            switch values.first {
            case "5": return values.count >= 2 && numbers.count >= 2 && (0...255).contains(numbers[1]) ? "48;5;\(numbers[1])" : nil
            case "2":
                let rgb = values.suffix(3).compactMap { Int($0) }
                return values.count >= 4 && rgb.count == 3 && rgb.allSatisfy({ (0...255).contains($0) })
                    ? "48;2;" + rgb.map(String.init).joined(separator: ";") : nil
            default: return nil
            }
        }
        let parts = parameters.split(separator: ";", omittingEmptySubsequences: false)
        var index = 0
        while index < parts.count {
            let part = parts[index]
            index += 1
            if part.contains(":") {
                // `48:5:n`, `48:2::r:g:b`: one parameter with its arguments.
                let values = part.split(separator: ":", omittingEmptySubsequences: false)
                if values.first == "48", let value = extended(values.dropFirst()) { color = value }
                continue
            }
            guard let code = part.isEmpty ? 0 : Int(part) else { continue }
            switch code {
            case 0: color = nil; reverse = false
            case 7: reverse = true
            case 27: reverse = false
            case 40...47, 100...107: color = "\(code)"
            case 49: color = nil
            case 38, 48, 58:
                let count = parts.dropFirst(index).first == "5" ? 2 : parts.dropFirst(index).first == "2" ? 4 : 0
                let values = parts[index..<min(parts.count, index + count)]
                if code == 48, let value = extended(values) { color = value }
                index += values.count
            default: continue
            }
        }
    }

    /// Visible rows with escape sequences and control characters removed and
    /// trailing blanks trimmed.
    static func screenRows(_ value: String) -> [String] {
        let clean = String(withoutEscapes(value).prefix(16_384)).unicodeScalars.reduce(into: "") { result, scalar in
            if scalar.value == 10 || scalar.value >= 32 && !(0x7f...0x9f).contains(scalar.value) {
                result.unicodeScalars.append(scalar)
            } else if scalar.value == 9 {
                result.unicodeScalars.append(" ")
            }
        }
        return clean.components(separatedBy: "\n").map(trimmingTrailingPadding)
    }

    static func trimmingTrailingPadding(_ row: String) -> String {
        guard row.last?.isWhitespace == true else { return row }
        var trimmed = row[...]
        while trimmed.last?.isWhitespace == true { trimmed.removeLast() }
        return String(trimmed)
    }

    /// Returns nil unless the *current cursor row* proves that the visible
    /// numbered menu is blocking and actionable. A stale viewport menu cannot
    /// produce a response macro.
    private static func legacyObserve(provider: AgentProviderID, visibleText: String, currentCursorLine: String?) -> AgentPromptObservationResult? {
        guard let cursor = currentCursorLine.map({ withoutEscapes($0) })?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cursor.isEmpty,
              cursorOwnsPrompt(cursor, provider: provider)
        else { return nil }
        let text = sanitize(visibleText)
        if provider == .codex {
            let rows = text.components(separatedBy: .newlines)
            if let approval = rows.lastIndex(where: isCodexCommandQuestion) {
                if let command = codexCommandApproval(rows, question: approval, cursor: cursor) { return command }
                // A malformed approval must not fall through to the loose
                // option scan. A later, different prompt may own the cursor.
                if rows.lastIndex(where: { isBlocking($0, provider: .codex) }) == approval { return nil }
            }
        }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard let start = lines.lastIndex(where: { isBlocking($0, provider: provider) }) else { return nil }
        let menu = lines[start...]
        var options: [AgentPromptMacroOption] = []
        for line in menu.prefix(16) {
            // A numbered row with an unknown Codex shortcut is not a menu we
            // can safely answer.  In particular, terminal text is never an
            // authority for arbitrary response bytes.
            guard let parsed = parseOption(line, provider: provider) else {
                if looksLikeOption(line) { return nil }
                continue
            }
            options.append(parsed)
            if options.count == 9 { break }
        }
        guard !options.isEmpty else { return nil }
        // Preserve the legacy parser's selection-neutral identity: moving the
        // highlighted marker must not make an old modal look new, while the
        // preceding command context still distinguishes two generic prompts.
        let preceding = lines[..<start]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(8)
        let stableSegment = lines[start...].prefix(16).map(selectionNeutralLine)
        let signature = (Array(preceding) + stableSegment)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\u{1f}")
        guard !signature.isEmpty else { return nil }
        let header = lines[start].trimmingCharacters(in: .whitespaces)
        return .init(signature: AgentPromptScreens.compact([signature]), options: options, kind: .permission,
                     question: looksLikeOption(header) ? nil : header, detail: preceding.suffix(4).joined(separator: "\n"))
    }

    private static func isCodexCommandQuestion(_ row: String) -> Bool {
        row.trimmingCharacters(in: .whitespaces).lowercased() == "would you like to run the following command?"
    }

    private static func codexCommandApproval(_ rows: [String], question: Int, cursor: String) -> AgentPromptObservationResult? {
        let suffix = rows[(question + 1)...]
        let footer = suffix.lastIndex { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("press enter to confirm") }
        let beforeFooter = suffix[..<(footer ?? rows.endIndex)]
        // The final numbered block starts at 1. Command lines above it can
        // themselves look like options, or even contain a numbered list.
        guard let last = beforeFooter.lastIndex(where: looksLikeOption) else { return nil }
        func optionColumn(_ row: String) -> Int { row.prefix { !$0.isNumber }.count }
        let column = optionColumn(rows[last])
        guard let start = beforeFooter.lastIndex(where: {
            looksLikeOption($0) && optionColumn($0) == column && parseOption($0, provider: .codex)?.id == "1"
        }) else { return nil }
        let menu = rows[start...last].filter { looksLikeOption($0) && optionColumn($0) == column }
        let header = rows[question].trimmingCharacters(in: .whitespaces)
        guard cursor == header || menu.contains(where: { $0.trimmingCharacters(in: .whitespaces) == cursor })
            || footer.map({ rows[$0].trimmingCharacters(in: .whitespaces) == cursor }) == true else { return nil }
        // On a narrow pane Codex wraps a long option onto rows indented to its
        // label, such as "with `npm test -- billing` (p)" under "2. Yes, and
        // don't ask again for commands that start". Those rows finish the
        // label and carry the shortcut, so a wrapped menu answers with the
        // same key as a wide one.
        var labels: [String] = []
        var continuing = false
        for row in rows[start..<(footer ?? rows.endIndex)] {
            let text = row.trimmingCharacters(in: .whitespaces)
            if looksLikeOption(row), optionColumn(row) == column {
                labels.append(row)
                continuing = true
            } else if continuing, !text.isEmpty, !looksLikeOption(row), row.prefix(while: { $0 == " " }).count >= column + 3 {
                // Codex wraps at a space and leaves it at the end of the row.
                let head = labels[labels.count - 1]
                labels[labels.count - 1] = String(head.reversed().drop { $0 == " " }.reversed()) + " " + text
            } else {
                continuing = false
            }
        }
        guard labels.count == menu.count else { return nil }
        var options: [AgentPromptMacroOption] = []
        for line in labels {
            guard let option = parseOption(line, provider: .codex), option.id == String(options.count + 1) else { return nil }
            options.append(option)
        }
        let asked = rows[(question + 1)..<start].map { $0.trimmingCharacters(in: .whitespaces) }
        let content = asked.drop(while: \.isEmpty)
        let request = content.first?.lowercased().hasPrefix("environment:") == true ? content.dropFirst() : content
        let command = request.firstIndex { $0.hasPrefix("$ ") } ?? request.endIndex
        let commandRows = request[command...].reversed().drop(while: \.isEmpty).reversed()
        let detailRows = request[..<command].filter { !$0.isEmpty } + commandRows
        let preview = (detailRows.prefix(12) + (detailRows.count > 12 ? ["…"] : [])).joined(separator: "\n")
        let detail = preview.count > 8_192 ? String(preview.prefix(8_191)) + "…" : preview
        let stableMenu = rows[start..<(footer ?? rows.endIndex)].map {
            selectionNeutralLine($0).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        let signature = ([header] + detailRows + stableMenu).joined(separator: "\u{1f}")
        // Keep the tail of a long request in the verified prompt identity.
        let identity = AgentPromptScreens.compact([signature])
        return .init(signature: identity, options: options, kind: .permission,
                     question: header, detail: detail)
    }

    private static func sanitize(_ value: String) -> String {
        String(withoutEscapes(value).prefix(16_384)).unicodeScalars.reduce(into: "") { result, scalar in
            if scalar.value == 10 || scalar.value == 9 || scalar.value >= 32 { result.unicodeScalars.append(scalar) }
        }
    }
    private static func isBlocking(_ line: String, provider: AgentProviderID) -> Bool {
        let lower = line.lowercased().trimmingCharacters(in: .whitespaces)
        switch provider {
        case .claude: return lower == "quick safety check:" || lower == "do you want to proceed?"
        case .codex:
            return isCodexCommandQuestion(line) ||
                lower.contains("do you trust the contents of this directory") ||
                lower == "approaching rate limits" ||
                lower.range(of: #"^[›❯>]?\s*1\.\s*yes,\s+(implement (this|the) plan|start implementing)\b"#, options: .regularExpression) != nil
        default: return false
        }
    }
    private static func cursorOwnsPrompt(_ line: String, provider: AgentProviderID) -> Bool {
        isBlocking(line, provider: provider) || line.range(of: #"^[›❯>]?\s*\d+\.\s+"#, options: .regularExpression) != nil || line.lowercased().contains("press enter") || line.lowercased().contains("esc to")
    }
    private static func parseOption(_ line: String, provider: AgentProviderID) -> AgentPromptMacroOption? {
        guard let regex = try? NSRegularExpression(pattern: #"^\s*([›❯>]?)\s*(\d+)\.\s+(.+?)(?:\s+\(([^()]*)\))?\s*$"#),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        // Regex groups are UTF-16 offsets and may cut a composed character,
        // such as a combining accent immediately after an opening parenthesis.
        func capture(_ group: Int) -> Substring? {
            guard let range = Range(match.range(at: group), in: line),
                  range.lowerBound == line.endIndex || line.indices.contains(range.lowerBound),
                  range.upperBound == line.endIndex || line.indices.contains(range.upperBound) else { return nil }
            return line[range]
        }
        guard let indexText = capture(2), let labelText = capture(3) else { return nil }
        let index = String(indexText)
        let shortcut: String
        if match.range(at: 4).location == NSNotFound {
            shortcut = ""
        } else {
            guard let captured = capture(4) else { return nil }
            shortcut = captured.lowercased()
        }
        guard let macro = responseMacro(provider: provider, index: index, shortcut: shortcut) else { return nil }
        var label = labelText.trimmingCharacters(in: .whitespaces)
        if !shortcut.isEmpty, label.lowercased().hasSuffix("(\(shortcut))") {
            label = String(label.dropLast(shortcut.count + 2)).trimmingCharacters(in: .whitespaces)
        }
        return .init(id: index, label: label, responseMacro: macro, isDefault: match.range(at: 1).length > 0)
    }
    /// Compiled response vocabulary shared with legacy presentation adapters.
    /// Terminal captures can select a known key; they can never author bytes.
    ///
    /// A digit alone answers: Claude, Kimi and Codex act on it immediately.
    /// A trailing Enter would reach whatever the answer revealed — the
    /// composer, with a draft in it, or the next question. Codex rows that
    /// require explicit confirmation only move the selection; the answer
    /// planner then sends Enter after seeing that same menu still open.
    public static func responseMacro(provider: AgentProviderID, index: String, shortcut: String) -> String? {
        guard let numeric = Int(index), (1...9).contains(numeric) else { return nil }
        switch provider {
        case .claude, .kimi: return "\(numeric)"
        case .codex: return shortcut.isEmpty ? "\(numeric)" : codexResponseMacros[shortcut]
        default: return nil
        }
    }

    static func looksLikeOption(_ line: String) -> Bool {
        line.range(of: #"^\s*(?:[›❯>]\s*)?\d+\.\s+"#, options: .regularExpression) != nil
    }
    /// Keep this mapping literal: it is the complete set of bytes that a
    /// visible Codex menu may cause this parser to emit.
    private static let codexResponseMacros: [String: String] = [
        "y": "y", "n": "n", "p": "p", "esc": "\u{1b}", "enter": "\r"
    ]
    private static func selectionNeutralLine(_ line: String) -> String {
        line.replacingOccurrences(
            of: #"^\s*[›❯>]\s*(\d+\.)"#,
            with: "$1",
            options: .regularExpression
        )
    }
}
