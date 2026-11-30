import XCTest
@testable import TesseraAgentCore

final class AgentClaudeFooterTests: XCTestCase {
    private let prose = "Inspect the pixel"
    private let image = #""/tmp/shot.png""#
    private let status = "  branch main"
    private let mode = "  ⏸ manual mode on"
    private let editor = "  ctrl+g to edit in VS Code"

    func testRound2CombiningMarkInLegacyPermissionOptionBlocksDeparture() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["Quick safety check:", rule, "❯ 1. Yes (\u{0301}x)", rule, mode]
        let visible = rows.joined(separator: "\n")
        XCTAssertEqual(AgentComposerEvidence.presence(provider: "claude", visibleText: visible,
            cursorLine: rows[2], text: image, cursorRow: 2), .unavailable)
        let request = AgentPromptObservationRequest(providerID: .claude, visibleText: visible, currentCursorLine: rows[2])
        XCTAssertNil(request.flatMap { AgentPromptGrammar.observe($0) })
        XCTAssertNotEqual(assess(prose, rows: rows, cursor: 2, cursorColumn: 12).safety, .readyReturn)
    }

    func testRound2NumberedTranscriptDoesNotVetoCleanComposer() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["1. Reproduce the issue", "2. Check the logs", "", rule, "❯ ", rule, mode]
        XCTAssertEqual(assess(prose, rows: rows, cursor: 4, cursorColumn: 2, requireEmpty: true).safety, .readyReturn)
        XCTAssertEqual(assess(image, rows: rows, cursor: 4, cursorColumn: 2).presence, .absent)

        let custom = ["1. Old output", "An unrelated line", " Next   ", "", rule, "❯ [Image #1]", rule, status, mode]
        let result = assess(image, rows: custom, cursor: 5, cursorColumn: 12)
        XCTAssertEqual(result.safety, .readyReturn)
        XCTAssertEqual(result.presence, .present)
    }

    func testSubmittedNumberedImagePromptAllowsDepartureAndNextSend() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["❯ 1. Inspect the screenshot", "  [Image #1]", "  ⎿ [Image #1]", "● Done", "",
                    rule, "❯ ", rule, mode]
        let submitted = "1. Inspect the screenshot\n" + #""/tmp/a.png""#
        XCTAssertEqual(assess(submitted, rows: rows, cursor: 6, cursorColumn: 2).presence, .absent)
        XCTAssertEqual(assess(prose, rows: rows, cursor: 6, cursorColumn: 2, requireEmpty: true).safety, .readyReturn)
    }

    func testSubmittedMultilineNumberedPromptAllowsNextSendAtEachWidth() {
        for columns in [56, 110, 300] {
            let rule = String(repeating: "─", count: columns)
            for output in ["● Done", "  ⎿ Done", "Plain transcript output"] {
                let rows = ["❯ 1. a", "  2. b", "  3. c", output, "", rule, "❯ ", rule, status, mode]
                XCTAssertEqual(assess(prose, rows: rows, cursor: 6, cursorColumn: 2, requireEmpty: true).safety,
                               .readyReturn, "\(columns) columns, \(output)")
            }
        }
    }

    func testHistoricalPermissionHeaderCannotBorrowAnOptionFromAnotherBlock() {
        let rule = String(repeating: "─", count: 110)
        let cjk = Array(repeating: String(repeating: "猫", count: 55), count: 7)
        let text = "1. Reproduce the issue"
        let rows = cjk + ["  Do you want to proceed?", "  Here are the steps we discussed.",
                          rule, "❯ " + text, rule, mode]
        XCTAssertEqual(assess(text, rows: rows, cursor: 10, cursorColumn: 24).safety, .readyReturn)

        for separator in ["  ⎿ Result", "● Done", "⏺ Done", "Here are the previous results."] {
            let history = ["Do you want to proceed?", separator, "❯ 1. a", "  2. b", "Plain output"]
            let empty = history + [rule, "❯ ", rule, status, mode]
            let result = assess(prose, rows: empty, cursor: 6, cursorColumn: 2, requireEmpty: true)
            XCTAssertEqual(result.safety, .readyReturn, separator)
            XCTAssertEqual(result.presence, .absent, separator)
        }
    }

    func testPlainTranscriptOutputSeparatesNumberedHistoryFromAnUnrelatedHint() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["❯ 1. a", "  2. b", "Plain transcript output", "Help · Esc to cancel",
                    rule, "❯ ", rule, mode]
        let result = assess(prose, rows: rows, cursor: 5, cursorColumn: 2, requireEmpty: true)
        XCTAssertEqual(result.safety, .readyReturn)
        XCTAssertEqual(result.presence, .absent)
    }

    func testLiveAlphaBetaMenuWithCustomStatusVetoesNormalSend() {
        let rule = String(repeating: "─", count: 56)
        let panel = ["● Waiting for your choice", rule, " ☐ Choice", "", "Which option should I use?", "",
                     "❯ 1. Alpha", "  2. Beta"]
        for hint in ["Enter to select · ↑/↓ to navigate · Esc to exit", "↑/↓ · Tab", "(esc)"] {
            let rows = panel + ["", hint, status, mode]
            for cursor in [6, 7] {
                let result = assess(prose, rows: rows, cursor: cursor, cursorColumn: 2, requireEmpty: true)
                XCTAssertTrue(result.safety == .unavailable || result.safety == .blocked, hint)
                XCTAssertEqual(result.presence, .unavailable, hint)
                let final = assess(prose, rows: rows, cursor: cursor, cursorColumn: 2)
                XCTAssertTrue(final.safety == .unavailable || final.safety == .blocked, hint)
            }
        }
    }

    func testRound2LargePaddedCustomFooterSupportsSendAndDeparture() {
        for (columns, height) in [(300, 60), (250, 70)] {
            let rule = String(repeating: "─", count: columns)
            func frame(_ draft: [String], above: [String] = []) -> [String] {
                let bottom = above + [rule] + draft + [rule, status, mode]
                let history = Array(repeating: "Ordinary transcript", count: height - bottom.count)
                return (history + bottom).map { $0 + String(repeating: " ", count: columns - $0.count) }
            }
            let text = prose + "\n" + image
            let filled = frame(["❯ " + prose, "  [Image #1]"])
            let empty = frame(["❯ "])
            let size = "\(columns)×\(height)"
            XCTAssertEqual(assess(text, rows: filled, cursor: height - 4, cursorColumn: 12).safety, .readyReturn, size)
            XCTAssertEqual(assess(text, rows: empty, cursor: height - 4, cursorColumn: 2).presence, .absent, size)
            XCTAssertEqual(assess(prose, rows: empty, cursor: height - 4, cursorColumn: 2, requireEmpty: true).safety,
                           .readyReturn, size)
            let option = "1. Yes, proceed"
            let permission = frame(["❯ [Image #1]", option], above: ["Quick safety check:"])
            let result = assess(image + "\n" + option, rows: permission, cursor: height - 4, cursorColumn: option.count)
            XCTAssertEqual(result.safety, .unavailable, size)
            XCTAssertEqual(result.presence, .unavailable, size)
        }
    }

    func testRound2PermissionMenuAndHintAboveCustomComposerVetoReturnAndDeparture() {
        let rule = String(repeating: "─", count: 56)
        let menu = [rule, "Do you want to proceed?", "❯ 1. Yes", "  2. No", "Esc to cancel · Tab to amend", rule]
        let footer = [rule, "branch main", mode]
        XCTAssertNotEqual(assess(image, rows: menu + ["❯ [Image #1]"] + footer, cursor: 6, cursorColumn: 12).safety,
                          .readyReturn)
        XCTAssertEqual(assess(image, rows: menu + ["❯ "] + footer, cursor: 6, cursorColumn: 2).presence, .unavailable)
    }

    func testRound2PaddedImageDraftAllowsUnprovableTrailingSpaces() {
        let rule = String(repeating: "─", count: 56)
        let rows = [rule, "❯ Inspect the pixel  ", "  [Image #1]", rule, mode]
        let padded = rows.map { $0 + String(repeating: " ", count: 56 - $0.count) }
        let text = "Inspect the pixel  \n" + #""/tmp/a.png""#
        XCTAssertEqual(assess(text, rows: padded, cursor: 2, cursorColumn: 12).safety, .readyReturn)
        XCTAssertEqual(nativeSafety(text, rows: rows, cursor: 2, columns: 56), .readyReturn)
    }

    func testRound2AccentedWordWrapMatchesInTextAndNativeGrid() {
        let rule = String(repeating: "─", count: 56)
        let beginning = String(repeating: "é", count: 54)
        let rows = [rule, "❯ " + beginning, "  clair", "  [Image #1]", rule, mode]
        let text = beginning + "clair\n" + #""/tmp/a.png""#
        XCTAssertEqual(assess(text, rows: rows, cursor: 3, cursorColumn: 12).safety, .readyReturn)
        XCTAssertEqual(nativeSafety(text, rows: rows, cursor: 3, columns: 56), .readyReturn)
    }

    func testRound2BothImageNumbersIndependentlyEarnReturn() {
        let rule = String(repeating: "─", count: 56)
        for (rendered, expected) in [("[Image #7]", AgentComposerEvidence.Safety.readyReturn), ("[Image #8]", .readyReturn),
                                     (image, .unavailable)] {
            let rows = ["❯ [Image #30]", "  Old prompt", rule, "❯ " + prose, "  " + rendered, rule, mode]
            XCTAssertEqual(assess(prose + "\n" + image, rows: rows, cursor: 4, cursorColumn: 12).safety, expected)
        }
    }

    func testRound2TextSendCannotSubmitAnActiveShellCommand() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["❯ previous request", rule, "! echo hello", rule, "  ! for shell mode"]
        XCTAssertEqual(assess("show status", rows: rows, cursor: 2, cursorColumn: 12).safety, .unavailable)
        XCTAssertEqual(assess("!echo hello", rows: rows, cursor: 2, cursorColumn: 12).safety, .readyReturn)
    }

    func testRound2DraftChevronCannotConfirmDeparture() {
        let rule = String(repeating: "─", count: 56)
        let rows = [rule, "❯ [Image #1]", "  ❯", rule, mode]
        XCTAssertEqual(assess(image, rows: rows, cursor: 2, cursorColumn: 3).presence, .unavailable)
    }

    func testRound2UnexpectedHardBreakAtWordBoundaryWithholdsReturn() {
        let rule = String(repeating: "─", count: 56)
        let text = "Inspect the pixel\n" + #""/tmp/a.png""#
        for footer in [[mode], ["branch main", mode]] {
            let rows = [rule, "❯ Inspect the", "  pixel", "  [Image #1]", rule] + footer
            let result = assess(text, rows: rows, cursor: 3, cursorColumn: 12)
            XCTAssertEqual(result.safety, .unavailable)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(nativeSafety(text, rows: rows, cursor: 3, columns: 56), .unavailable)
            let hardLine = "Inspect the\npixel\n" + #""/tmp/a.png""#
            XCTAssertEqual(assess(hardLine, rows: rows, cursor: 3, cursorColumn: 12).safety, .readyReturn)

            let longLine = "Inspect " + String(repeating: "a", count: 45)
            let wrap = [rule, "❯ " + longLine, "  pixel", "  [Image #1]", rule] + footer
            let softLine = longLine + " pixel\n" + #""/tmp/a.png""#
            XCTAssertEqual(assess(softLine, rows: wrap, cursor: 3, cursorColumn: 12).safety, .readyReturn)
            XCTAssertEqual(nativeSafety(softLine, rows: wrap, cursor: 3, columns: 56), .readyReturn)
        }
    }

    func testWrapProofAllowsClaudesTwoCellRightGutter() {
        // Claude 2.1.302 holds a composer row to `columns - 2` cells.
        let columns = 36
        let rule = String(repeating: "─", count: columns)
        let image = #""/tmp/a.png""#
        let footer = [rule, status, mode]
        // " exactly." needs 9 cells. Free cells: 9 and 10 are the gutter's
        // wraps; with 11 free the word would have fit.
        for (head, expected) in [("CLAUDE-IPHONE-NARROW-300B", AgentComposerEvidence.Safety.readyReturn),
                                 ("CLAUDE-IPHONE-NARROW-300", .readyReturn), ("CLAUDE-IPHONE-NARROW-30", .unavailable)] {
            let rows = [rule, "❯ Synthetic QA. Reply", "  " + head, "  exactly.", "  [Image #1]"] + footer
            let text = "Synthetic QA. Reply " + head + " exactly.\n" + image
            XCTAssertEqual(assess(text, rows: rows, cursor: 4, cursorColumn: 12).safety, expected, head)
            XCTAssertEqual(nativeSafety(text, rows: rows, cursor: 4, columns: columns), expected, head)
        }
        // A long word splits at the gutter, not at the edge.
        let word = String(repeating: "Q", count: 40)
        let split = [rule, "❯ " + word.prefix(32), "  " + word.dropFirst(32), "  [Image #1]"] + footer
        XCTAssertEqual(assess(word + "\n" + image, rows: split, cursor: 3, cursorColumn: 12).safety, .readyReturn)
        XCTAssertEqual(nativeSafety(word + "\n" + image, rows: split, cursor: 3, columns: columns), .readyReturn)
        let early = [rule, "❯ " + word.prefix(29), "  " + word.dropFirst(29), "  [Image #1]"] + footer
        XCTAssertEqual(assess(word + "\n" + image, rows: early, cursor: 3, cursorColumn: 12).safety, .unavailable)
        XCTAssertEqual(nativeSafety(word + "\n" + image, rows: early, cursor: 3, columns: columns), .unavailable)
    }

    func testDialogEvidenceAnywhereWithholdsReturnAndDeparture() {
        let columns = 56
        let rule = String(repeating: "─", count: columns)
        let createFile = ["Create file", "Do you want to create", "  ❯ 1.",
                          "  2. Yes, and switch to accept edits", "  3. No"]
        let features = [rule, "☐ Features", "Which features should ship first?", "❯ 1. Search", "  2. Export",
                        "Enter to select · Tab/Arrow keys to navigate · Esc to", "cancel"]
        func check(above: [String], below: [String], label: String) {
            func frame(_ draft: String) -> [String] {
                (above + [rule, draft, rule] + below).map {
                    $0.padding(toLength: columns, withPad: " ", startingAt: 0)
                }
            }
            let cursor = above.count + 1
            XCTAssertEqual(assess(image, rows: frame("❯ [Image #1]"), cursor: cursor, cursorColumn: 12).safety,
                           .unavailable, label)
            XCTAssertEqual(assess(image, rows: frame("❯ "), cursor: cursor, cursorColumn: 2).presence,
                           .unavailable, label)
        }
        check(above: [], below: createFile + [mode], label: "Create file below the box")
        check(above: features, below: [status, mode], label: "Features menu above the box")
        for evidence in [
            ["Do you want to create", "❯ 1."], ["› 1.", "(esc)"], ["❯ 1. Yes", "2. No (esc)"],
            ["1. Yes", "2. No", "Tab to amend"],
            ["1. Alpha", "2. Beta", "Menu controls · Esc to", "cancel"],
            ["❯ 1. Alpha", "2. Beta", "Tab/Arrow keys to", "navigate"]
        ] {
            check(above: evidence + ["", "Unrelated transcript"], below: [status, mode],
                  label: evidence.joined(separator: " / "))
        }
        check(above: [], below: ["ctx:5% · Esc to cancel", mode], label: "Hint in a stock footer")
    }

    func testDialogWordsInsideDraftAndOrdinaryTranscriptQuestionsAreAllowed() {
        let rule = String(repeating: "─", count: 56)
        for footer in [[mode], [status, mode]] {
            let text = "1. Enter to select\nQuick safety check:\n" + image
            let rows = ["What should we test?", "1. The keyboard", "2. The cursor", "Esc to", "", "cancel",
                        rule, "❯ 1. Enter to select", "  Quick safety check:", "  [Image #1]", rule] + footer
            let result = assess(text, rows: rows, cursor: 9, cursorColumn: 12)
            XCTAssertEqual(result.safety, .readyReturn)
            XCTAssertEqual(result.presence, .present)
        }
    }

    func testCroppedStockBoxStillRejectsAnUnprovableWrapAfterTheLeadingImage() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["❯ [Image #1]", "  " + prose, rule, mode]
        let unexpectedBreak = assess(image + " " + prose, rows: rows, cursor: 1, cursorColumn: prose.count + 2)
        XCTAssertEqual(unexpectedBreak.safety, .unavailable)
        XCTAssertEqual(unexpectedBreak.presence, .unavailable)
        let expectedBreak = assess(image + "\n" + prose, rows: rows, cursor: 1, cursorColumn: prose.count + 2)
        XCTAssertEqual(expectedBreak.safety, .readyReturn)
        XCTAssertEqual(expectedBreak.presence, .present)
    }

    func testDenseIPadTranscriptKeepsCleanCustomComposerAvailable() {
        let columns = 300
        let rule = String(repeating: "─", count: columns)
        let history = Array(repeating: String(repeating: "x", count: 280), count: 64)
        func frame(_ draft: [String], above: [String]) -> [String] {
            (above + Array(history.dropLast(above.count)) + [rule] + draft + [rule, status, mode])
                .map { $0.padding(toLength: columns, withPad: " ", startingAt: 0) }
        }
        let text = prose + "\n" + image
        let filled = frame(["❯ " + prose, "  [Image #1]"], above: [])
        let empty = frame(["❯ ", " "], above: [])
        XCTAssertEqual(filled.count, 70)
        XCTAssertEqual(empty.count, 70)
        XCTAssertEqual(assess(text, rows: filled, cursor: 66, cursorColumn: 12).safety, .readyReturn)
        XCTAssertEqual(assess(text, rows: empty, cursor: 65, cursorColumn: 2).presence, .absent)
        XCTAssertEqual(assess(prose, rows: empty, cursor: 65, cursorColumn: 2, requireEmpty: true).safety, .readyReturn)

        for evidence in [["Quick safety check:", "1. Yes"], ["❯ 1.", "Esc to cancel"],
                         ["1. Alpha", "2. Beta", "Menu controls · Esc to", "cancel"]] {
            let dialog = frame(["❯ " + prose, "  [Image #1]"], above: evidence)
            let clearedDuringDialog = frame(["❯ ", " "], above: evidence)
            XCTAssertEqual(assess(text, rows: dialog, cursor: 66, cursorColumn: 12).safety, .unavailable)
            XCTAssertEqual(assess(text, rows: clearedDuringDialog, cursor: 65, cursorColumn: 2).presence, .unavailable)
        }
    }

    func testClippedStockAgentsHintCanConfirmDepartureAt48Columns() {
        let rule = String(repeating: "─", count: 48)
        let footer = mode + " · ? for shortcuts · ← for …"
        XCTAssertEqual(assess(image, rows: [rule, "❯ ", rule, footer], cursor: 1, cursorColumn: 2).presence, .absent)

        let widerRule = rule + "─"
        let padded = footer.padding(toLength: 49, withPad: " ", startingAt: 0)
        XCTAssertEqual(assess(image, rows: [widerRule, "❯ ", widerRule, padded], cursor: 1, cursorColumn: 2).presence,
                       .unavailable)
        let bare = String(repeating: " ", count: 41) + "← for …"
        XCTAssertEqual(assess(image, rows: [rule, "❯ ", rule, bare], cursor: 1, cursorColumn: 2).presence, .unavailable)
    }

    private func assess(_ text: String, draft: [String], footer: [String], columns: Int = 56,
                        separator: String? = nil, literalImagePathsOnly: Bool = false)
        -> (presence: AgentComposerEvidence.Presence, safety: AgentComposerEvidence.Safety) {
        let rule = String(repeating: "─", count: columns)
        return assess(text, rows: [rule] + draft + [separator ?? rule] + footer, cursor: draft.count,
            literalImagePathsOnly: literalImagePathsOnly)
    }

    private func assess(_ text: String, rows: [String], cursor: Int, cursorColumn: Int? = nil, cursorVisible: Bool = true,
                        requireEmpty: Bool = false, literalImagePathsOnly: Bool = false)
        -> (presence: AgentComposerEvidence.Presence, safety: AgentComposerEvidence.Safety) {
        let screen = rows.joined(separator: "\n")
        return (
            AgentComposerEvidence.presence(provider: "claude", visibleText: screen, cursorLine: rows[cursor],
                text: text, cursorRow: cursor, literalImagePathsOnly: literalImagePathsOnly),
            AgentComposerEvidence.safety(provider: "claude", visibleText: screen, cursorRow: cursor,
                cursorColumn: cursorColumn, cursorVisible: cursorVisible, requireEmpty: requireEmpty,
                queueWhenWorking: false, text: text, literalImagePathsOnly: literalImagePathsOnly)
        )
    }

    private func nativeSafety(_ text: String, rows: [String], cursor: Int, columns: Int) -> AgentComposerEvidence.Safety {
        let column = rows[cursor].count
        let cells = rows.enumerated().map { index, row in
            row.padding(toLength: columns, withPad: " ", startingAt: 0).enumerated().map { offset, character in
                TerminalScreenEvidence.Cell(text: String(character), width: 1, style: index == cursor && offset == column ? 8 : 0)
            }
        }
        let screen = TerminalScreenEvidence(columns: columns, cells: cells, wrappedRows: rows.map { _ in false },
            cursorRow: cursor, cursorColumn: column, cursorVisible: false, isAlternate: false)
        return AgentComposerEvidence.safety(provider: "claude", visibleText: "", cursorRow: cursor, cursorColumn: column,
            cursorVisible: false, requireEmpty: false, queueWhenWorking: false, text: text, screen: screen)
    }

    func testOneCustomStatusRowAcceptsBothImageOrders() {
        for (text, draft) in [
            (prose + "\n" + image, ["❯ " + prose, "  [Image #1]"]),
            (image + "\n" + prose, ["❯ [Image #1]", "  " + prose])
        ] {
            let result = assess(text, draft: draft, footer: [status, mode])
            XCTAssertEqual(result.presence, .present)
            XCTAssertEqual(result.safety, .readyReturn)
        }
    }

    func testMatchingCustomComposerRulesEarnReturnAndConfirmDepartureAtEachWidth() {
        let text = prose + "\n" + image
        let status = "  Fixture status"
        let marker = "  [Image #1]"
        let caret = "\u{1b}[7m \u{1b}[0m"
        for columns in [49, 56, 110] {
            let rule = String(repeating: "─", count: columns)
            let filled = [rule, "❯\u{a0}" + prose, marker + caret, rule, status, mode]
            let result = assess(text, rows: filled, cursor: 2, cursorColumn: marker.count, cursorVisible: false)
            XCTAssertEqual(result.presence, .present, "\(columns) columns")
            XCTAssertEqual(result.safety, .readyReturn, "\(columns) columns")

            let idleHint = columns == 49 ? " · ? for shortcuts · ← for a…" : " · ← for agents"
            let empty = [rule, "❯\u{a0}" + caret, rule, status, mode + idleHint]
            let after = assess(text, rows: empty, cursor: 1, cursorColumn: 2, cursorVisible: false, requireEmpty: true)
            XCTAssertEqual(after.presence, .absent, "\(columns) columns")
            XCTAssertEqual(after.safety, .readyReturn, "\(columns) columns")
        }
    }

    func testStockAndTwoLineCustomLayoutsKeepBothImageOrders() {
        for columns in [110, 49, 56] {
            let rule = String(repeating: "─", count: columns)
            let footer = columns == 56 ? [status, "  Build passing", mode] : [mode]
            let afterFooter = columns == 49 ? [mode + " · ? for shortcuts · ← for a…"] : footer
            for (text, first, second) in [
                (prose + "\n" + image, prose, "[Image #1]"),
                (image + "\n" + prose, "[Image #1]", prose)
            ] {
                let filled = [rule, "❯\u{a0}" + first, "  " + second + "\u{1b}[7m \u{1b}[0m", rule] + footer
                let before = assess(text, rows: filled, cursor: 2, cursorColumn: second.count + 2, cursorVisible: false)
                XCTAssertEqual(before.presence, .present, "\(columns) columns")
                XCTAssertEqual(before.safety, .readyReturn, "\(columns) columns")
                let empty = [rule, "❯\u{a0}\u{1b}[7m \u{1b}[0m", rule] + afterFooter
                XCTAssertEqual(assess(text, rows: empty, cursor: 1, cursorColumn: 2, cursorVisible: false).presence,
                               .absent, "\(columns) columns")
            }
        }
    }

    func testFlushLeftAndThreeRowStatusWithModeAndEditorHints() {
        for footer in [
            ["branch main", mode],
            ["project tessera", status, "  tests passing", mode, "  ctrl+g to edit in VS Code"]
        ] {
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer, columns: 110)
            XCTAssertEqual(result.presence, .present)
            XCTAssertEqual(result.safety, .readyReturn)
        }
    }

    func testEmptyComposerConfirmsDepartureWithCustomStatusOrPhoneHint() {
        for (columns, footer) in [
            (56, [status, mode]),
            (56, ["← for agents"]),
            (56, [mode + " · ← for agents"]),
            (49, [mode + " · ? for shortcuts · ← for a…"])
        ] {
            XCTAssertEqual(assess(prose + "\n" + image, draft: ["❯ "], footer: footer, columns: columns).presence, .absent)
        }
    }

    func testAgentsHintCannotAuthorizePastingIntoOrSubmittingAnExistingDraft() {
        let text = prose + "\n" + image
        for (columns, footer) in [
            (56, ["← for agents", mode]),
            (56, [mode + " · ← for agents"]),
            (49, [mode + " · ? for shortcuts · ← for a…"])
        ] {
            let rule = String(repeating: "─", count: columns)
            let above = [rule, "❯ Keep this header"]
            let below = [rule] + footer
            let empty = assess(text, rows: above + ["  ❯ "] + below, cursor: 2, requireEmpty: true)
            XCTAssertEqual(empty.presence, .unavailable)
            XCTAssertEqual(empty.safety, .unavailable)
            let filled = assess(text, rows: above + ["  ❯ " + prose, "    [Image #1]"] + below, cursor: 3)
            XCTAssertEqual(filled.presence, .unavailable)
            XCTAssertEqual(filled.safety, .unavailable)
        }
    }

    func testCustomStatusRefusesExtraProseAndPartialImageConversion() {
        for (text, draft) in [
            (prose + "\n" + image, ["❯ Extra " + prose, "  [Image #1]"]),
            (prose + "\n" + image + "\n" + #""/tmp/b.png""#, ["❯ " + prose, "  [Image #1]", #"  "/tmp/b.png""#])
        ] {
            let result = assess(text, draft: draft, footer: [status, mode])
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
        }
    }

    func testSelectorBelowComposerCannotOwnTheDraftCursor() {
        let choices = [status, " Do you want to proceed?", " ❯ 1. Yes", "   2. No"]
        for footer in [choices + [mode], choices + ["────", mode]] {
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertNotEqual(result.safety, .readyReturn)
        }
    }

    func testUnhighlightedApprovalBelowComposerIsRefused() {
        let approval = [" Do you want to proceed?", "   1. Yes", "   2. No"]
        for footer in [[status] + approval + [mode], approval + [status, mode]] {
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
        }
    }

    func testUnrecognizedClippedHintCannotConfirmDeparture() {
        for suffix in ["←…", "← for approval…"] {
            let result = assess(prose + "\n" + image, draft: ["❯ "], footer: [status, mode + " · " + suffix])
            XCTAssertEqual(result.presence, .unavailable)
        }
    }

    func testExtraRuleOrNinthFooterRowIsRefused() {
        for footer in [[status, "  ━━━━━  ", mode], Array(repeating: status, count: 8) + [mode]] {
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
        }
    }

    func testShellModeFooterVetoesImageMarkerAndLiteralPath() {
        let rule = String(repeating: "─", count: 38)
        let footer = ["  ! for shell mode", editor]
        let empty = ([rule, "! echo already typed", "  ❯", rule] + footer).joined(separator: "\n")
        XCTAssertEqual(AgentComposerEvidence.safety(provider: "claude", visibleText: empty, cursorRow: 2,
            cursorVisible: true, requireEmpty: true, queueWhenWorking: false), .unavailable)
        let shell = ([rule, "! echo already typed", rule] + footer).joined(separator: "\n")
        XCTAssertEqual(AgentComposerEvidence.safety(provider: "claude", visibleText: shell, cursorRow: 1,
            cursorVisible: true, requireEmpty: false, queueWhenWorking: false, text: "!echo already typed"), .readyReturn)
        for (rendering, literal) in [("[Image #1]", false), (image, true)] {
            let result = assess(prose + "\n" + image,
                draft: ["! echo already typed", "  ❯ " + prose, "    " + rendering],
                footer: footer, columns: 38, literalImagePathsOnly: literal)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
        }
    }

    func testMidRowShellLabelVetoesEmptyPromptImageMarkerAndLiteralPath() {
        let text = prose + "\n" + image
        for (columns, shellStatus, finalHint) in [
            (38, "branch main · ! for shell mode", editor),
            (56, "ctx:5% · ! for shell mode", mode + " · ← for agents")
        ] {
            let rule = String(repeating: "─", count: columns)
            let footer = [rule, shellStatus, finalHint]
            // The first frame is the partial shell redraw. The intact box isolates the label veto.
            for above in [[rule, "! echo already typed"], [rule]] {
                let empty = assess(text, rows: above + ["  ❯"] + footer, cursor: above.count, requireEmpty: true)
                XCTAssertEqual(empty.presence, .unavailable)
                XCTAssertEqual(empty.safety, .unavailable)
                for (rendering, literal) in [("[Image #1]", false), (image, true)] {
                    let rows = above + ["  ❯ " + prose, "    " + rendering] + footer
                    let result = assess(text, rows: rows, cursor: above.count + 1, literalImagePathsOnly: literal)
                    XCTAssertEqual(result.presence, .unavailable)
                    XCTAssertEqual(result.safety, .unavailable)
                }
            }
        }
    }

    func testPermissionChoiceWithEitherChevronVetoesReturn() {
        for marker in ["›", "❯"] {
            let footer = ["Quick safety check:", marker + " 1. Yes, proceed", mode]
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(result.presence, .unavailable, marker)
            XCTAssertEqual(result.safety, .unavailable, marker)
        }
        let rule = String(repeating: "─", count: 56)
        let shell = [rule, "! echo ok", rule, "  ! for shell mode", "› 1. Yes, proceed", "(esc)", mode]
        XCTAssertEqual(assess("!echo ok", rows: shell, cursor: 1).safety, .unavailable)
    }

    func testUnmarkedChoicesRequireDialogEvidenceBelowTheComposer() {
        let choices = ["  1. Yes", "  2. No", mode]
        let text = prose + "\n" + image
        let draft = ["❯ " + prose, "  [Image #1]"]
        let question = ["Do you want to create", "permissions-integration-report-for-android.txt?"]
        let permission = assess(text, draft: draft, footer: question + choices)
        XCTAssertEqual(permission.presence, .unavailable)
        XCTAssertEqual(permission.safety, .unavailable)
        let statusRows = assess(text, draft: draft, footer: [status] + choices)
        XCTAssertEqual(statusRows.presence, .present)
        XCTAssertEqual(statusRows.safety, .readyReturn)
    }

    func testQuestionHeaderVetoesReturnBeforeAnyChoicesAreDrawn() {
        let text = prose + "\n" + image
        let rule = String(repeating: "─", count: 56)
        for header in [["Do you want to proceed?"], ["Do you want to create", "  permissions-integration-report-for-android.txt?  "]] {
            let footer = [rule] + header + [mode]
            let result = assess(text, rows: [rule, "❯ " + prose, "  [Image #1]"] + footer, cursor: 2)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
            let empty = assess(text, rows: [rule, "❯ "] + footer, cursor: 1, requireEmpty: true)
            XCTAssertEqual(empty.presence, .unavailable)
            XCTAssertEqual(empty.safety, .unavailable)
        }
        let shell = [rule, "! echo already typed", rule, "  ! for shell mode", "Do you want to proceed?", editor]
        XCTAssertEqual(assess("!echo already typed", rows: shell, cursor: 1).safety, .unavailable)
    }

    func testProceedQuestionBelowShortRuleCannotBoundTheDraft() {
        let separators = ["────", String(repeating: "─", count: 19),
                          String(repeating: "━", count: 49), String(repeating: "-", count: 49)]
        for separator in separators {
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"],
                footer: ["Do you want to proceed?", mode], separator: separator)
            XCTAssertEqual(result.presence, .unavailable, separator)
            XCTAssertEqual(result.safety, .unavailable, separator)
        }
        let twenty = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: [status, mode], columns: 20)
        XCTAssertEqual(twenty.presence, .present)
        XCTAssertEqual(twenty.safety, .readyReturn)
    }

    func testPartialRedrawCannotHideAnUnfinishedParagraph() {
        let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"],
            footer: ["also send the unfinished paragraph", "──", mode], separator: "---")
        XCTAssertEqual(result.presence, .unavailable)
        XCTAssertEqual(result.safety, .unavailable)
    }

    func testIndentedTwentyCellDividerCannotHideTheNextParagraph() {
        let divider = "  " + String(repeating: "─", count: 20)
        let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"],
            footer: ["  also send this paragraph", "──", mode], columns: 56, separator: divider)
        XCTAssertEqual(result.presence, .unavailable)
        XCTAssertEqual(result.safety, .unavailable)
    }

    func testEqualTypedDividersCannotHideTheRestOfTheDraft() {
        let text = prose + "\n" + image
        let rule = String(repeating: "─", count: 56)
        let short = String(repeating: "─", count: 20)
        for divider in ["  " + short, short] {
            let above = [rule, "❯ Keep this header", divider]
            let below = [divider, "  also send this paragraph", "──", mode]
            let empty = assess(text, rows: above + ["  ❯ "] + below, cursor: 3, requireEmpty: true)
            XCTAssertEqual(empty.presence, .unavailable)
            XCTAssertEqual(empty.safety, .unavailable)
            let filled = assess(text, rows: above + ["  ❯ " + prose, "    [Image #1]"] + below, cursor: 4)
            XCTAssertEqual(filled.presence, .unavailable)
            XCTAssertEqual(filled.safety, .unavailable)
        }
    }

    func testCustomPreflightRequiresTheRuleImmediatelyAboveThePrompt() {
        let text = prose + "\n" + image
        let rule = String(repeating: "─", count: 56)
        let short = String(repeating: "─", count: 19)
        let heavy = String(repeating: "━", count: 56)
        let ascii = String(repeating: "-", count: 56)
        let frames: [([String], String)] = [
            ([], rule), ([rule, ""], rule), ([rule], String(rule.dropLast())),
            ([" " + rule], rule + "  "), ([rule], " " + rule),
            ([short], short), ([heavy], heavy), ([ascii], ascii)
        ]
        for (above, bottom) in frames {
            let rows = above + ["❯ ", bottom, status, mode]
            let result = assess(text, rows: rows, cursor: above.count, requireEmpty: true)
            XCTAssertEqual(result.safety, .unavailable, rows.joined(separator: "\n"))
            XCTAssertEqual(result.presence, .unavailable, rows.joined(separator: "\n"))
        }
        let padded = assess(text, rows: [rule + " ", "❯ ", rule + "  ", status, mode], cursor: 1, requireEmpty: true)
        XCTAssertEqual(padded.safety, .readyReturn)
        XCTAssertEqual(padded.presence, .absent)
    }

    func testCustomPreflightUsesTheMatchedBottomRule() {
        let rule = String(repeating: "─", count: 56)
        let inner = "  " + String(repeating: "─", count: 20)
        let occupied = [rule, "❯ ", inner, "  also send this paragraph", rule, status, mode]
        XCTAssertEqual(assess(prose, rows: occupied, cursor: 1, requireEmpty: true).safety, .occupied)
        let shell = [rule, "! echo already typed", inner, "  ! for shell mode", rule, status, mode]
        XCTAssertEqual(assess("!echo already typed", rows: shell, cursor: 1).safety, .unavailable)
    }

    func testQuestionWithSplitHintsCannotConfirmDeparture() throws {
        let fixture = AgentPromptScreenFixtures.claudeAskSingleTyped
        let rows = fixture.text.components(separatedBy: "\n")
        let cursor = try XCTUnwrap(fixture.cursorRow)
        XCTAssertEqual(rows[cursor], "❯ 4. abc 123")
        let editorHint = "ctrl+g to edit in VS Code"
        let splitHints = Array(rows.dropLast()) + ["Enter to select · ↑/↓ to navigate ·", editorHint]
        // Keep option 4 and its inner rule. A trailing mode row interrupts the dialog's own hint footer.
        let wrappedHint = Array(rows.prefix(cursor + 2)) + ["Enter to", "select ·"]
        let dialogFrames = [splitHints, wrappedHint + [editorHint]]
        for frame in dialogFrames {
            XCTAssertEqual(AgentPromptScreens.claude(frame)?.kind, .question)
        }
        for frame in dialogFrames + [wrappedHint + [mode]] {
            for visible in [fixture.cursorVisible, true] {
                let result = assess(prose + "\n" + image, rows: frame, cursor: cursor, cursorVisible: visible)
                XCTAssertEqual(result.presence, .unavailable)
                XCTAssertEqual(result.safety, .unavailable)
            }
        }
    }

    func testSelectorHintsVetoReturnWithoutVisibleChoices() {
        for footer in [["Enter to select", mode], ["↑/↓ to navigate", mode], ["Esc to cancel", mode],
                       ["Enter to", "select · Esc to", "cancel", mode], ["Esc to", "cancel", mode],
                       ["Tab/Arrow keys to", "navigate", mode],
                       [status, "ctx:5% · Esc to cancel"]] {
            let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(result.presence, .unavailable, footer.joined(separator: "\n"))
            XCTAssertEqual(result.safety, .unavailable, footer.joined(separator: "\n"))
        }
    }

    func testSelectedChatOptionWithSplitHintsCannotConfirmDeparture() throws {
        let fixture = AgentPromptScreenFixtures.claudeAskChatSelected
        let rows = fixture.text.components(separatedBy: "\n")
        let selected = try XCTUnwrap(rows.firstIndex(of: "❯ 5. Chat about this"))
        let rule = try XCTUnwrap(rows.prefix(selected).last)
        for gap in [[], [""]] {
            let frame = Array(rows.prefix(through: selected)) + [rule, "Enter to"] + gap + ["select ·", mode]
            for visible in [fixture.cursorVisible, true] {
                let result = assess(prose + "\n" + image, rows: frame, cursor: selected, cursorVisible: visible)
                XCTAssertEqual(result.presence, .unavailable)
                XCTAssertEqual(result.safety, .unavailable)
            }
        }
    }

    func testLargeCustomFrameStillChecksTheWholeScreenForADialog() throws {
        let rows = AgentPromptScreenFixtures.claudeAskChatSelected.text.components(separatedBy: "\n")
        let selected = try XCTUnwrap(rows.firstIndex(of: "❯ 5. Chat about this"))
        let rule = try XCTUnwrap(rows.prefix(selected).last)
        let history = Array(repeating: String(repeating: "x", count: rule.count), count: 150)
        let cursor = history.count + selected + 1
        let frame = history + Array(rows.prefix(through: selected)) + ["    [Image #1]", rule, "   Fixture status", "   ⏸ manual mode on"]
        let visible = frame.joined(separator: "\n")
        XCTAssertNil(AgentPromptObservationRequest(providerID: .claude, visibleText: visible, currentCursorLine: frame[cursor]))
        XCTAssertEqual(AgentPromptScreens.claude(frame)?.kind, .question)
        let result = assess("5. Chat about this\n" + image, rows: frame, cursor: cursor)
        XCTAssertEqual(result.presence, .unavailable)
        XCTAssertEqual(result.safety, .unavailable)
    }

    func testImageSafetyKeepsTheRawDialogVetoOnAPaddedNextRow() {
        let rule = String(repeating: "─", count: 56)
        // Trimming " Next   " extends the option block to the older option 1.
        let rows = [rule, " ☐ Widget", "  1. Old", " Next   ", "  1. First", rule,
                    "❯ 2. Chat about this", "    [Image #1]", rule, "   Fixture status", "   ⏸ manual mode on"]
        XCTAssertEqual(AgentPromptScreens.claude(rows)?.kind, .question)
        let result = assess("2. Chat about this\n" + image, rows: rows, cursor: 7)
        XCTAssertEqual(result.presence, .unavailable)
        XCTAssertEqual(result.safety, .unavailable)
    }

    func testShortUnclippedAgentHintCannotIdentifyTheFooter() {
        let hint = "  ← for …".padding(toLength: 110, withPad: " ", startingAt: 0)
        for draft in [["❯ " + prose, "  [Image #1]"], ["❯ "]] {
            let result = assess(prose + "\n" + image, draft: draft, footer: [status, hint], columns: 110)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
        }
    }

    func testFooterVetoesDialogHeadersAndShellModeBeforeChoicesDraw() {
        let text = prose + "\n" + image
        let rule = String(repeating: "─", count: 56)
        let draft = [rule, "❯ " + prose, "  [Image #1]", rule]
        for footer in [["Quick safety check:"], ["Quick safety check"], ["│ Quick safety check:"],
                       ["Review your answers"], ["☐ Choose a widget"],
                       ["Would you like to proceed?"], ["! for shell", "mode"],
                       ["! for shell", "", "mode"]] {
            let rows = draft + footer + [mode]
            let result = assess(text, rows: rows, cursor: 2)
            XCTAssertEqual(result.presence, .unavailable, "\(footer)")
            XCTAssertEqual(result.safety, .unavailable, "\(footer)")
            XCTAssertEqual(nativeSafety(text, rows: rows, cursor: 2, columns: 56), .unavailable, "\(footer)")
        }
    }

    func testLargeHistoryCannotHidePermissionAndOnlyOversizedReaderWindowRefusesCleanBox() {
        let rule = String(repeating: "─", count: 110)
        let history = Array(repeating: String(repeating: "┄", count: 110), count: 50)
        let box = [rule, "❯ [Image #1]", "1. Yes, proceed", rule, status, mode]
        let text = image + "\n1. Yes, proceed"
        for prefix in [["Quick safety check:"], history + ["Quick safety check:"]] {
            let result = assess(text, rows: prefix + box, cursor: prefix.count + 2)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
            XCTAssertEqual(nativeSafety(text, rows: prefix + box, cursor: prefix.count + 2, columns: 110), .unavailable)
        }
        let cursor = history.count + 2
        let result = assess(image + "\n" + prose, rows: history + [rule, "❯ [Image #1]", "  " + prose, rule, status, mode],
                            cursor: cursor)
        XCTAssertEqual(result.presence, .present)
        XCTAssertEqual(result.safety, .readyReturn)

        let wideRule = String(repeating: "─", count: 300)
        let dense = Array(repeating: String(repeating: "┄", count: 300), count: 24)
        let oversizedWindow = dense + [wideRule, "❯ [Image #1]", "  " + prose, wideRule, status, mode]
        let unavailable = assess(image + "\n" + prose, rows: oversizedWindow, cursor: dense.count + 2)
        XCTAssertEqual(unavailable.presence, .unavailable)
        XCTAssertEqual(unavailable.safety, .unavailable)
    }

    func testPermissionSelectorAtTheCursorCannotConfirmImageDeparture() {
        let rule = String(repeating: "─", count: 56)
        let rows = ["Quick safety check:", "1. Yes, proceed", rule, "❯ 2. No", rule, status, mode]
        let result = assess(prose + "\n" + image, rows: rows, cursor: 3)
        XCTAssertEqual(result.presence, .unavailable)
        XCTAssertNotEqual(result.safety, .readyReturn)
    }

    func testPaddedStatusRowsWithNumberedTranscriptKeepImageReady() {
        let columns = 300
        let rule = String(repeating: "─", count: columns)
        let marker = "  [Image #1]"
        func padded(_ row: String) -> String { row + String(repeating: " ", count: columns - row.count) }
        func rightAligned(_ row: String) -> String { String(repeating: " ", count: columns - row.count) + row }
        let history = [padded("1. output")] + Array(repeating: padded(""), count: 11)
        let caret = marker + "\u{1b}[7m \u{1b}[0m" + String(repeating: " ", count: columns - marker.count - 1)
        let footer = (0..<7).map { rightAligned("s\($0)") } + [rightAligned("◐ medium · /effort")]
        let visible = (history + [rule, padded("❯ " + prose), caret, rule] + footer).joined(separator: "\n")
        XCTAssertEqual(AgentComposerEvidence.safety(provider: "claude", visibleText: visible, cursorRow: 14,
            cursorColumn: marker.count, cursorVisible: false, requireEmpty: false, queueWhenWorking: false,
            text: prose + "\n" + image), .readyReturn)
    }

    func testPaddedClippedBareAgentsHintCannotIdentifyTheFooter() {
        let hint = String(repeating: " ", count: 45) + "← for …" + String(repeating: " ", count: 4)
        XCTAssertEqual(hint.count, 56)
        let result = assess(prose + "\n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: [hint])
        XCTAssertEqual(result.presence, .unavailable)
        XCTAssertEqual(result.safety, .unavailable)
    }

    func testImageDraftRefusesAnUnexpectedShortRowBreakInsideAWord() {
        let draft = ["❯ Inspect the pi", "  xel", "  [Image #1]"]
        for footer in [[mode], [status, mode]] {
            let result = assess(prose + "\n" + image, draft: draft, footer: footer)
            XCTAssertEqual(result.presence, .unavailable)
            XCTAssertEqual(result.safety, .unavailable)
            XCTAssertEqual(assess("Inspect the pi\nxel\n" + image, draft: draft, footer: footer).safety, .readyReturn)
        }
        let full = String(repeating: "a", count: 53) + "p"
        XCTAssertEqual(assess(full + "ixel\n" + image, draft: ["❯ " + full, "  ixel", "  [Image #1]"],
                              footer: [mode]).safety, .readyReturn)
    }

    func testImageDraftNeedsTypedTrailingSpacesButAllowsRedrawBlanks() {
        let rule = String(repeating: "─", count: 56)
        let draft = ["❯ " + prose + "  ", "  [Image #1]"]
        for footer in [[mode], [status, mode]] {
            // Claude can erase a shortened row with blank cells, so extra
            // blanks before the newline are not a different draft.
            let result = assess(prose + "\n" + image, draft: draft, footer: footer)
            XCTAssertEqual(result.presence, .present)
            XCTAssertEqual(result.safety, .readyReturn)
            XCTAssertEqual(assess(prose + "  \n" + image, draft: draft, footer: footer).safety, .readyReturn)
            XCTAssertEqual(nativeSafety(prose + "  \n" + image, rows: [rule] + draft + [rule] + footer,
                                        cursor: 2, columns: 56), .readyReturn)
            // A short row that lacks the typed spaces is not the draft.
            let missing = assess(prose + "  \n" + image, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(missing.presence, .unavailable)
            XCTAssertEqual(missing.safety, .unavailable)
        }
    }

    func testChoicesImmediatelyAboveTheRetainedImageComposerVetoReturn() {
        let rule = String(repeating: "─", count: 56)
        for footer in [[mode], [status, mode]] {
            for choices in [["Do you want to proceed?", "❯ 1. Yes", "  2. No"], ["› 1. Yes", "(esc)"],
                            ["Quick safety check:", "1. Yes, proceed"], ["1. Yes", "2. No", "Enter to select"]] {
                let rows = choices + [rule, "❯ " + prose, "  [Image #1]", rule] + footer
                let result = assess(prose + "\n" + image, rows: rows, cursor: choices.count + 2)
                XCTAssertEqual(result.presence, .unavailable, "\(choices)")
                XCTAssertEqual(result.safety, .unavailable, "\(choices)")
            }
        }
    }

    func testRetainedProseAndPartialImagePathCannotConfirmDeparture() {
        for footer in [[mode], [status, mode]] {
            for draft in [["❯ " + prose, #"  "/tmp/sh"#], ["❯ " + prose]] {
                let result = assess(prose + "\n" + image, draft: draft, footer: footer)
                XCTAssertEqual(result.presence, .unavailable)
            }
            XCTAssertEqual(assess(prose + "\n" + image, draft: ["❯ "], footer: footer).presence, .absent)
        }
    }

    func testWideClaudeDraftCanParkTheCaretOnTheNextRow() {
        let rule = String(repeating: "─", count: 56)
        let caret = "  \u{1b}[7m \u{1b}[0m"
        for (glyph, count) in [("猫", 27), ("a", 54), ("猫", 26), ("a", 53)] {
            let text = String(repeating: glyph, count: count)
            let rows = [rule, "❯ " + text, caret, rule, mode]
            let key = AgentComposerEvidence.submissionKey(provider: "claude", visibleText: rows.joined(separator: "\n"),
                cursorLine: caret, text: text, queueWhenWorking: false, cursorRow: 2)
            let fillsRow = count == 27 || count == 54
            XCTAssertEqual(key, fillsRow ? .return : nil, "\(count) \(glyph)")
        }
    }

    func testFourCustomRowsPlusModeAndEditorAcceptTheDraftAndConfirmDeparture() {
        let text = prose + "\n" + image
        let custom = ["  project tessera", status, "  tests passing", "  model info"]
        for footer in [custom + [mode, editor], custom + ["  build debug", "  profile local", mode, editor]] {
            let result = assess(text, draft: ["❯ " + prose, "  [Image #1]"], footer: footer)
            XCTAssertEqual(result.presence, .present)
            XCTAssertEqual(result.safety, .readyReturn)
            XCTAssertEqual(assess(text, draft: ["❯ "], footer: footer).presence, .absent)
        }
        let trailingStatus = assess(text, draft: ["❯ " + prose, "  [Image #1]"], footer: [mode, status])
        XCTAssertEqual(trailingStatus.presence, .unavailable)
        XCTAssertEqual(trailingStatus.safety, .unavailable)
    }

    func testStockFooterKeepsItsShortRuleAndFourRowLimit() {
        let text = prose + "\n" + image
        let draft = ["❯ " + prose, "  [Image #1]"]
        let stock = ["ctx:5%", mode, "? for shortcuts", editor]
        let four = assess(text, draft: draft, footer: stock, separator: "---")
        XCTAssertEqual(four.presence, .present)
        XCTAssertEqual(four.safety, .readyReturn)
        let shortcuts = assess(text, draft: draft, footer: [mode + " · ? for shortcuts · ← for agents"], separator: "---")
        XCTAssertEqual(shortcuts.presence, .present)
        XCTAssertEqual(shortcuts.safety, .readyReturn)
        let unboxed = assess(text, rows: draft + ["────", "ctx:5% · ! for shell mode?", mode], cursor: 1)
        XCTAssertEqual(unboxed.presence, .present)
        XCTAssertEqual(unboxed.safety, .readyReturn)
        let five = assess(text, draft: draft, footer: [""] + stock, separator: "---")
        XCTAssertEqual(five.presence, .unavailable)
        XCTAssertEqual(five.safety, .unavailable)
    }

    func testCodexKeepsItsOwnCustomStatusLayout() {
        let row = "› " + prose
        let custom = "project tessera · branch main"
        for (separator, expected) in [("", AgentComposerEvidence.Presence.present), ("────", .unavailable)] {
            let screen = [row, separator, custom, "? for shortcuts"].joined(separator: "\n")
            XCTAssertEqual(AgentComposerEvidence.presence(provider: "codex", visibleText: screen, cursorLine: row,
                text: prose, cursorRow: 0), expected)
        }
    }
}
