import XCTest

/// Coordinator-run only. Every launch stays inside a DEBUG host-free fixture.
final class DocumentReviewProbe: XCTestCase {
    // Tests keep going after a failed check (XCTest's default): one run should
    // report every problem it can reach. A hard dependency uses XCTUnwrap.
    private func launch(_ state: String, kind: String = "markdown", largestText: Bool = false, longQuote: Bool = false,
                        waitsForChrome: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        if longQuote { app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_LONG_QUOTE"] = "1" }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_HARNESS"] = "1"
        // Logs any animation still running every 10 s (an iPhone HTML case sometimes never idles).
        app.launchEnvironment["TESSERA_ANIMATION_CENSUS"] = "1"
        app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_STATE"] = state
        app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_KIND"] = kind
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app.launch()
        // A real Button survives SwiftUI's full-frame container merging.
        if waitsForChrome { XCTAssertTrue(app.buttons["artifacts-address"].waitForExistence(timeout: 15)) }
        return app
    }
    private func openPreview(_ app: XCUIApplication) {
        let row = app.buttons["document-review-send-preview"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        for _ in 0..<8 where !row.isHittable { app.swipeUp() }
        row.tap()
    }
    private func closePreview(_ app: XCUIApplication) {
        let back = app.navigationBars["Preview"].buttons.matching(
            NSPredicate(format: "label == %@ OR label == %@", "Send Review", "Back")
        ).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5)); back.tap()
    }
    private func waitForPreview(_ app: XCUIApplication) {
        openPreview(app)
        let preview = app.staticTexts["document-review-send-json"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Document review"), object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        closePreview(app)
    }
    private func showComments(_ app: XCUIApplication) {
        if UIDevice.current.userInterfaceIdiom == .phone {
            app.buttons["document-review-comments"].tap()
        }
    }
    private func pageChromeOffset(_ app: XCUIApplication, _ page: XCUIElement) -> CGFloat {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return 0 }
        let tabs = app.descendants(matching: .any).matching(identifier: "artifacts-tab-strip").firstMatch
        let bottom = tabs.exists ? tabs.frame.maxY + 6 : app.buttons["artifacts-address"].frame.maxY + 6
        return max(0, bottom - page.frame.minY)
    }
    private static func frames(of identifier: String, in snapshot: XCUIElementSnapshot) -> [CGRect] {
        (snapshot.identifier == identifier ? [snapshot.frame] : []) + snapshot.children.flatMap { frames(of: identifier, in: $0) }
    }
    /// Earlier reviews' comments start folded under one row in the list.
    private func showEarlier(_ app: XCUIApplication) {
        let earlier = app.buttons["document-review-earlier"]
        XCTAssertTrue(earlier.waitForExistence(timeout: 5), "earlier comments fold under one row")
        if earlier.value as? String != "Expanded" { earlier.tap() }
    }
    private func closeComments(_ app: XCUIApplication) {
        let fold = app.buttons["document-review-fold"]
        if fold.exists { fold.tap() }
        else { app.navigationBars["Comments"].buttons["Close"].tap() }
    }
    private func dismissComposerKeepingDraft(_ app: XCUIApplication) {
        let input = app.textFields["document-review-comment-input"]
        if UIDevice.current.userInterfaceIdiom == .pad {
            // The card stays through taps on the page; Close puts it away.
            let close = app.buttons["document-review-comment-input-close"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            close.tap()
        } else {
            let sheet = app.descendants(matching: .any)["document-review-comment-input-sheet"]
            XCTAssertTrue(sheet.waitForExistence(timeout: 5))
            let start = sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 8))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        XCTAssertTrue(input.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["document-review-comment-input-resume"].waitForExistence(timeout: 5))
    }
    /// Comments now opens full-height on iPhone too.
    private func expandPhoneCommentsSheet(_ app: XCUIApplication, settling element: XCUIElement) {
        waitForStableFrame(element)
    }
    private func waitForStableFrame(_ element: XCUIElement) {
        let deadline = Date().addingTimeInterval(3)
        var previous = element.frame
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let current = element.frame
            if !current.isEmpty && current == previous { return }
            previous = current
        } while Date() < deadline
        XCTFail("sheet control frame did not settle")
    }
    private func markControl(_ app: XCUIApplication) -> XCUIElement { app.buttons["document-review-mode"] }
    func testPhoneLandscapeAX5ComposerKeepsActionsAboveKeyboardAndFirstQuoteLineReachable() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("compact-height iPhone regression") }
        let app = launch("composer", largestText: true, longQuote: true)
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        let input = app.textFields["document-review-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "enable the simulator software keyboard")
        XCUIDevice.shared.orientation = .landscapeLeft
        let cancel = app.buttons["document-review-comment-input-cancel"]
        let addComment = app.buttons["document-review-comment-input-add"]
        let visible = NSPredicate { _, _ in
            app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height &&
                cancel.isHittable && addComment.isHittable &&
                cancel.frame.maxY <= keyboard.frame.minY && addComment.frame.maxY <= keyboard.frame.minY
        }
        expectation(for: visible, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.descendants(matching: .any)["document-review-comment-input-sheet"].exists, "compact review stays in a system sheet")
        // Typing after rotation proves the focused field and keyboard survived
        // the layout transition, including a comment that grows beyond one line.
        input.tap(); input.typeText(" landscape\nsecond line")
        XCTAssertTrue((input.value as? String ?? "").contains("landscape"))
        for action in [cancel, addComment] {
            XCTAssertGreaterThanOrEqual(action.frame.height, 43.99)
            XCTAssertGreaterThanOrEqual(action.frame.width, 43.99)
            XCTAssertGreaterThanOrEqual(action.frame.minY, app.windows.firstMatch.frame.minY)
        }
        let editor = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-editor").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let context = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-context").firstMatch
        let quote = app.staticTexts["document-review-comment-input-quote"]
        let location = app.staticTexts["document-review-comment-input-location"]
        XCTAssertTrue(quote.exists); XCTAssertTrue(location.exists)
        waitForStableFrame(editor)
        // A visible sliver or an offscreen AX element is insufficient. Measure
        // a complete first line with the fixture's same-font single-line location.
        let lineHeight = location.frame.height
        XCTAssertGreaterThan(lineHeight, 0)
        func firstLineShown() -> Bool {
            let viewport = editor.frame.intersection(context.frame).intersection(app.windows.firstMatch.frame)
            return !viewport.isNull && quote.frame.minY >= viewport.minY - 0.5 &&
                quote.frame.minY + lineHeight <= min(viewport.maxY, keyboard.frame.minY) + 0.5
        }
        // A swipe that reaches the top overscrolls the context, which keeps
        // moving after the finger lifts (int-ios8 read 0.8 pt short mid-way
        // after an earlier read passed): judge each swipe once it settles.
        var swipes = 0
        while !firstLineShown(), swipes < 4 { editor.swipeDown(velocity: .slow); swipes += 1; waitForStableFrame(quote) }
        XCTAssertTrue(firstLineShown(), "first quote line \(quote.frame) is unreachable in \(editor.frame)")
        XCTAssertTrue(keyboard.exists, "revealing context must keep the software keyboard open")
        for action in [cancel, addComment] {
            XCTAssertTrue(action.isHittable)
            XCTAssertLessThanOrEqual(action.frame.maxY, keyboard.frame.minY)
        }
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "document-composer-iphone-landscape-ax5-keyboard-long-quote"; capture.lifetime = .keepAlways; add(capture)
        input.tap(); input.typeText(" still editing")
        XCTAssertTrue((input.value as? String ?? "").contains("still editing"))
        XCTAssertTrue(keyboard.exists)
        addComment.tap()
        XCTAssertTrue(app.buttons["artifacts-address"].waitForExistence(timeout: 5), "ending the composer restores browser chrome")
    }

    /// Run on an iPad in landscape and an iPhone in portrait, software keyboard enabled.
    func testComposerActionsFitAtLargestTextSizeAboveSoftwareKeyboard() {
        let app = launch("composer", largestText: true)
        defer { app.terminate() }
        let input = app.textFields["document-review-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let presentation = app.descendants(matching: .any)[UIDevice.current.userInterfaceIdiom == .pad
            ? "document-review-comment-input-card" : "document-review-comment-input-sheet"]
        XCTAssertTrue(presentation.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "document-review-comment-input-add").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "document-review-comment-input-cancel").count, 1)
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "enable the simulator software keyboard")
        input.typeText("\nsecond line\nthird line")
        let cancel = app.buttons["document-review-comment-input-cancel"]
        let addComment = app.buttons["document-review-comment-input-add"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertTrue(addComment.exists)
        let visible = NSPredicate { _, _ in
            cancel.isHittable && addComment.isHittable &&
                cancel.frame.maxY <= keyboard.frame.minY && addComment.frame.maxY <= keyboard.frame.minY
        }
        expectation(for: visible, evaluatedWith: nil)
        // The keyboard and AX5 relayout can take longer than 5 s on a loaded machine.
        waitForExpectations(timeout: 15)
        XCTAssertFalse(app.buttons["document-review-bar-send"].exists, "sending is hidden on both widths while composing")
        XCTAssertGreaterThanOrEqual(input.frame.height, 30, "the editor retains a complete line at AX5")
        XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY)
        // The quote keeps a viewport above the field and never runs under it.
        let context = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-context").firstMatch
        XCTAssertLessThanOrEqual(context.frame.maxY, input.frame.minY + 0.5, "quote viewport \(context.frame) runs under the field \(input.frame)")
        XCTAssertGreaterThanOrEqual(context.frame.height, 12, "a line of the quote stays visible")
        revealQuote(app.staticTexts["document-review-comment-input-quote"], in: context)
        XCTAssertEqual(addComment.label, "Add Comment")
        // AX labels remain complete even when glyphs truncate. Compare the actual
        // target to the full label's intrinsic width at the requested text size: the
        // composer buttons may shrink their label to 80 % (minimumScaleFactor), no further.
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits)
        let labelWidth = ("Add Comment" as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThanOrEqual(addComment.frame.width, labelWidth * 0.8)
        // An unwrapped label that no longer fits would spill past its column.
        let column = UIDevice.current.userInterfaceIdiom == .pad ? presentation.frame : app.windows.firstMatch.frame
        for button in [cancel, addComment] {
            XCTAssertLessThanOrEqual(button.frame.maxX, column.maxX + 0.5, "\(button.identifier) spills out: \(button.frame) vs \(column)")
            XCTAssertGreaterThanOrEqual(button.frame.minX, column.minX - 0.5)
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertLessThanOrEqual(button.frame.maxY, keyboard.frame.minY)
        }
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "document-composer-ax5-keyboard"; capture.lifetime = .keepAlways; add(capture)
        addComment.tap()
        XCTAssertTrue(app.buttons["document-review-bar-send"].waitForExistence(timeout: 5))
    }

    func testModeOffCommentsRemainListedAndComposerReturnsUnchanged() {
        let app = launch("composer", kind: "text")
        defer { app.terminate() }
        let input = app.textFields["document-review-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let original = input.value as? String
        let mode = app.buttons["document-review-mode"]
        dismissComposerKeepingDraft(app)
        mode.tap()
        XCTAssertFalse(input.exists)
        XCTAssertTrue((mode.value as? String ?? "").contains("1 unsent comment"))
        app.buttons["artifacts-tab-menu"].tap()
        app.buttons["document-review-menu-comments"].tap()
        XCTAssertTrue(app.buttons["document-review-comment-1"].waitForExistence(timeout: 5))
        closeComments(app)
        mode.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, original)
    }

    func testModeOffCommentsSheetCanCopyAndSendTheReview() {
        for action in ["copy", "confirm"] {
            let app = launch("reading", kind: "text")
            let mode = app.buttons["document-review-mode"]
            XCTAssertTrue((mode.value as? String ?? "").contains("Off"))
            XCTAssertTrue((mode.value as? String ?? "").contains("1 unsent comment"))
            app.buttons["artifacts-tab-menu"].tap()
            app.buttons["document-review-menu-comments"].tap()
            let send = app.buttons["document-review-list-send"]
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            expandPhoneCommentsSheet(app, settling: send)
            XCTAssertTrue(send.isEnabled); send.tap()
            waitForPreview(app)
            let deliver = app.buttons["document-review-send-" + action]
            XCTAssertTrue(deliver.waitForExistence(timeout: 5))
            for _ in 0..<8 where !deliver.isHittable { app.swipeUp() }
            XCTAssertTrue(deliver.isEnabled); deliver.tap()
            let result = action == "copy" ? "Review copied" : "Review handed to the agent send queue"
            XCTAssertTrue(app.staticTexts[result].waitForExistence(timeout: 10), "delivery must finish with comment mode off")
            closeComments(app)
            XCTAssertTrue(mode.waitForExistence(timeout: 5))
            XCTAssertTrue((mode.value as? String ?? "").contains("Off"))
            XCTAssertTrue((mode.value as? String ?? "").contains("0 unsent comments"))
            app.terminate()
        }
    }

    /// Peer r7 R-23: with Comment Mode on and the rail folded, Comments from Tab Actions opens
    /// the inspector. The review bar stayed under it and covered the rail's Send button, so
    /// the first tap missed. Checked at the default and the largest text size, where the peer
    /// saw it.
    func testCommentsFromTabActionsLeaveNoBarOverTheInspectorsSend() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("the regular-width inspector is iPad only") }
        for largest in [false, true] {
            let app = launch("drafts", kind: "text", largestText: largest)
            defer { app.terminate() }
            let fold = app.buttons["document-review-fold"]
            if fold.waitForExistence(timeout: 5) { fold.tap() }
            let bar = app.descendants(matching: .any).matching(identifier: "document-review-bar").firstMatch
            XCTAssertTrue(bar.waitForExistence(timeout: 5), "folding the rail shows the bar (largest=\(largest))")
            app.buttons["artifacts-tab-menu"].tap()
            app.buttons["document-review-menu-comments"].tap()
            let send = app.buttons["document-review-bar-send"]
            XCTAssertTrue(send.waitForExistence(timeout: 5), "largest=\(largest)")
            // gate38: no bar was drawn, yet an element named "document-review-bar" stayed in the
            // tree. What matters is that nothing lies over Send and the first tap opens the sheet.
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: bar)
            if XCTWaiter.wait(for: [gone], timeout: 5) != .completed {
                // One static snapshot: the element can still leave between a live query and
                // its frame, and a frame read with no match fails the test by itself.
                let frames = (try? app.snapshot()).map { Self.frames(of: "document-review-bar", in: $0) } ?? []
                for frame in frames {
                    XCTAssertFalse(!frame.isEmpty && frame.intersects(send.frame),
                                   "a bar \(frame) over the inspector's Send \(send.frame) (largest=\(largest))")
                }
                let tree = XCTAttachment(string: app.debugDescription)
                tree.name = "R-23 tree with a bar element largest=\(largest)"; tree.lifetime = .keepAlways; add(tree)
            }
            XCTAssertTrue(send.isHittable, "largest=\(largest)")
            // The label is the full title even when drawn truncated: the wrap is checked by eye.
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "R-23 inspector send largest=\(largest)"; shot.lifetime = .keepAlways; add(shot)
            // The peer's first tap on the covered Send did nothing.
            send.tap()
            XCTAssertTrue(app.buttons["document-review-send-confirm"].waitForExistence(timeout: 10), "the first tap opens the send sheet (largest=\(largest))")
        }
    }

    /// A short comment gets a content-sized editor, not the composer's whole height budget.
    func testComposerEditorFitsAShortCommentAndKeepsTheQuoteAboveTheField() {
        let app = launch("composer")
        defer { app.terminate() }
        let input = app.textFields["document-review-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        let editor = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-editor").firstMatch
        let quote = app.staticTexts["document-review-comment-input-quote"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(quote.exists)
        waitForStableFrame(editor)
        let window = app.windows.firstMatch.frame
        XCTAssertLessThanOrEqual(editor.frame.height, quote.frame.height + input.frame.height + 80,
                                 "editor \(editor.frame) reserves more than its quote \(quote.frame) and field \(input.frame)")
        XCTAssertLessThan(editor.frame.height, window.height * 0.4)
        XCTAssertGreaterThanOrEqual(input.frame.minY, quote.frame.maxY - 0.5, "the field never covers the quote")
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "document-composer-short-comment"; capture.lifetime = .keepAlways; add(capture)
    }

    func testLargestTextComposerSurvivesFoldingIPadRailWithSoftwareKeyboard() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad rail placement; phone bottom placement is covered separately") }
        let app = launch("composer", largestText: true)
        defer { app.terminate() }
        XCTAssertTrue(app.otherElements["document-review-rail"].waitForExistence(timeout: 10))
        let before = app.textFields["document-review-comment-input"]
        XCTAssertTrue(before.waitForExistence(timeout: 5))
        let original = before.value as? String
        dismissComposerKeepingDraft(app)
        app.buttons["document-review-fold"].tap()
        app.buttons["document-review-comment-input-resume"].tap()
        let input = app.textFields["document-review-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5), "folding the inspector preserves the card draft")
        XCTAssertEqual(input.value as? String, original)
        XCTAssertTrue(app.descendants(matching: .any)["document-review-comment-input-card"].exists)
        // The composer can appear while the rail is still animating out.
        let folded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                               object: app.otherElements["document-review-rail"])
        XCTAssertEqual(XCTWaiter.wait(for: [folded], timeout: 3), .completed, "the rail folds away")
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "enable the simulator software keyboard")
        input.typeText(" folded rail comment")
        let cancel = app.buttons["document-review-comment-input-cancel"]
        let addComment = app.buttons["document-review-comment-input-add"]
        let visible = NSPredicate { _, _ in
            cancel.isHittable && addComment.isHittable &&
                cancel.frame.maxY <= keyboard.frame.minY && addComment.frame.maxY <= keyboard.frame.minY
        }
        expectation(for: visible, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(app.staticTexts["document-review-comment-input-quote"].exists)
        let editor = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-editor").firstMatch
        XCTAssertGreaterThan(editor.frame.height, 0)
        let context = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-context").firstMatch
        XCTAssertLessThanOrEqual(context.frame.maxY, input.frame.minY + 0.5, "quote viewport \(context.frame) runs under the field \(input.frame)")
        revealQuote(app.staticTexts["document-review-comment-input-quote"], in: context)
        XCTAssertTrue(app.staticTexts["document-review-comment-input-quote"].isHittable)
        XCTAssertTrue(keyboard.exists)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "document-composer-folded-rail-ax5-keyboard"; capture.lifetime = .keepAlways; add(capture)
        addComment.tap()
        app.buttons["document-review-comments"].tap()
        XCTAssertTrue(app.buttons["document-review-bar-send"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.otherElements["document-review-rail"].waitForExistence(timeout: 5))
    }

    /// DR-25: a quote taller than its viewport starts at its first line and
    /// scrolls to its end. The old layout sized the scroll view to the whole
    /// quote and capped the frame, showing only a sliver from its middle.
    func testLongQuoteStartsInItsViewportAndScrollsAtLargestTextWithSoftwareKeyboard() {
        let app = launch("composer", largestText: true, longQuote: true)
        defer { app.terminate() }
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let input = app.textFields["document-review-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "enable the simulator software keyboard")
        input.typeText(" long quote")
        let addComment = app.buttons["document-review-comment-input-add"]
        let visible = NSPredicate { _, _ in addComment.isHittable && addComment.frame.maxY <= keyboard.frame.minY }
        expectation(for: visible, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        let quote = app.staticTexts["document-review-comment-input-quote"]
        let context = app.descendants(matching: .any).matching(identifier: "document-review-comment-input-context").firstMatch
        XCTAssertTrue(quote.exists)
        XCTAssertTrue(quote.label.contains("rateLimit") && quote.label.contains("Keep counts in memory"), "long-quote fixture missing: \(quote.label)")
        // The quote shows at most three lines under its location line; at the largest
        // size with the keyboard up that still overflows the capped viewport.
        XCTAssertGreaterThan(quote.frame.maxY, context.frame.maxY + 8, "the quote \(quote.frame) must overflow its viewport \(context.frame) for this check to bite")
        XCTAssertLessThanOrEqual(context.frame.maxY, input.frame.minY + 0.5, "quote viewport \(context.frame) runs under the field \(input.frame)")
        let atRest = XCTAttachment(screenshot: app.screenshot())
        atRest.name = "document-composer-long-quote-\(pad ? "card" : "phone")-ax5-keyboard"; atRest.lifetime = .keepAlways; add(atRest)
        revealQuote(quote, in: context)
        let scrolled = XCTAttachment(screenshot: app.screenshot())
        scrolled.name = "document-composer-long-quote-\(pad ? "card" : "phone")-ax5-keyboard-end"; scrolled.lifetime = .keepAlways; add(scrolled)
        XCTAssertTrue(keyboard.exists)
    }

    func testEveryStateHasItsKeyIdentifiers() {
        // About 25 launches: 270–400 s on a quiet simulator, past a 7-minute default when loaded.
        executionTimeAllowance = 600
        for state in ["empty", "drafts", "sent", "missing", "mark", "composer", "send", "send-failure", "no-agent", "restored", "agent-off", "offline", "loaded", "load-failure", "stale", "pending-delivery", "retry-refused", "limit", "comparison"] {
            let app = launch(state)
            XCTAssertTrue(app.textViews["document-review-text"].waitForExistence(timeout: 10) || ["agent-off", "comparison", "send", "send-failure"].contains(state))
            switch state {
            case "empty":
                showComments(app)
                XCTAssertTrue(app.staticTexts["document-review-empty"].waitForExistence(timeout: 5))
            case "drafts", "no-agent":
                showComments(app)
                XCTAssertTrue(app.buttons["document-review-comment-1"].waitForExistence(timeout: 5))
            case "sent":
                showComments(app)
                // Sent comments leave the review: folded away, unnumbered.
                XCTAssertFalse(app.buttons["document-review-comment-1"].exists)
                XCTAssertFalse(app.staticTexts["document-review-sent"].exists)
                showEarlier(app)
                XCTAssertTrue(app.staticTexts["document-review-sent"].firstMatch.waitForExistence(timeout: 5))
            case "missing":
                showComments(app)
                XCTAssertTrue(app.staticTexts["document-review-missing"].waitForExistence(timeout: 5))
            case "restored":
                showComments(app)
                showEarlier(app)
                XCTAssertTrue(app.staticTexts["document-review-earlier-missing"].waitForExistence(timeout: 5))
            case "mark":
                XCTAssertTrue(app.otherElements["document-review-outline"].waitForExistence(timeout: 5))
                XCTAssertTrue(markControl(app).waitForExistence(timeout: 5))
            case "composer":
                XCTAssertTrue(app.textFields["document-review-comment-input"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.textViews["document-review-text"].exists)
                // The keyboard follows focus; a loaded simulator took over 5 s (gate54).
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15))
                XCTAssertTrue(app.textViews["document-review-text"].value as? String != nil)
            case "send":
                XCTAssertTrue(app.buttons["document-review-send-preview"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["document-review-send-copy"].exists)
                XCTAssertTrue(app.buttons["document-review-bar-agent"].label.contains("lead"))
                waitForPreview(app)
            case "send-failure":
                XCTAssertTrue(app.staticTexts["document-review-send-error"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["document-review-send-confirm"].exists)
                XCTAssertTrue(app.buttons["document-review-bar-agent"].label.contains("lead"))
                waitForPreview(app)
            case "offline":
                showComments(app)
                XCTAssertTrue(app.staticTexts["document-review-offline"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["document-review-comment-1"].exists)
            case "loaded":
                // Only this review's draft is pinned; the host's sent and saved comments are earlier ones.
                let marker = app.buttons["document-review-pin-1"]
                XCTAssertTrue(marker.waitForExistence(timeout: 5))
                XCTAssertFalse(marker.label.contains("2"), marker.label)
                XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "document-review-pin-")).count, 1)
                showComments(app)
                XCTAssertTrue(app.buttons["document-review-comment-1"].waitForExistence(timeout: 5))
                XCTAssertFalse(app.buttons["document-review-comment-2"].exists)
                showEarlier(app)
                XCTAssertTrue(app.staticTexts["document-review-sent"].firstMatch.waitForExistence(timeout: 5))
                XCTAssertTrue(app.staticTexts["document-review-saved"].firstMatch.exists)
            case "load-failure":
                showComments(app)
                XCTAssertTrue(app.staticTexts["document-review-load-failure"].waitForExistence(timeout: 5))
                showEarlier(app)
                XCTAssertTrue(app.staticTexts["document-review-saved"].firstMatch.waitForExistence(timeout: 5))
            case "stale":
                // A conflict leads back to Send; it is not an unreadable page (peer r9).
                // Checked before the list opens: on iPhone its sheet covers the bar.
                XCTAssertTrue(app.buttons["document-review-conflict"].firstMatch.waitForExistence(timeout: 5))
                XCTAssertFalse(app.buttons["document-review-retry"].exists)
                showComments(app)
                XCTAssertTrue(app.staticTexts["document-review-error"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["document-review-comment-1"].exists)
            case "pending-delivery", "retry-refused":
                showComments(app)
                XCTAssertTrue(app.buttons["document-review-arrived"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["document-review-send-again"].exists)
            case "limit":
                XCTAssertTrue(app.textFields["document-review-comment-input"].exists)
                XCTAssertTrue(app.staticTexts["document-review-comment-input-error"].waitForExistence(timeout: 5))
            case "comparison":
                XCTAssertTrue(app.navigationBars["Changes Since Your Review"].waitForExistence(timeout: 5))
            default: break
            }
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "document-review-" + state; attachment.lifetime = .keepAlways; add(attachment)
            app.terminate()
        }
    }
    func testPageSendFixturesWaitForRendererAndRetainChosenLead() {
        for kind in ["html", "forwarded"] {
            for scene in ["send", "send-failure"] {
                let app = launch(scene, kind: kind)
                waitForPreview(app)
                XCTAssertTrue(app.buttons["document-review-bar-agent"].label.contains("lead"))
                XCTAssertTrue(app.buttons["document-review-send-confirm"].exists)
                if scene == "send-failure" { XCTAssertTrue(app.staticTexts["document-review-send-error"].exists) }
                app.terminate()
            }
        }
    }

    /// A save the host refuses as stale (exit 3) closes the sheet, reloads the
    /// saved comments and keeps the local draft, without any delivery state.
    func testStaleSendReloadsAndKeepsTheDraft() {
        let app = launch("stale")
        showComments(app)
        let error = app.staticTexts["document-review-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        app.buttons[UIDevice.current.userInterfaceIdiom == .phone ? "document-review-list-send" : "document-review-bar-send"].tap()
        waitForPreview(app)
        let confirm = app.buttons["document-review-send-confirm"]
        XCTAssertTrue(confirm.isHittable)
        confirm.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: confirm)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(error.label.contains("Another review was saved"), error.label)
        XCTAssertFalse(app.buttons["document-review-arrived"].exists)
        XCTAssertFalse(app.buttons["document-review-send-again"].exists)
        XCTAssertTrue(app.buttons["document-review-comment-1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons[UIDevice.current.userInterfaceIdiom == .phone ? "document-review-list-send" : "document-review-bar-send"].exists)
        // The chrome reads "Comments Reloaded · Send Again", not "Can't Read This Page"
        // (peer r9), and opens the send sheet again. On iPhone it is under the list.
        if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["Close"].firstMatch.tap() }
        let conflict = app.buttons["document-review-conflict"].firstMatch
        XCTAssertTrue(conflict.waitForExistence(timeout: 5), "the chrome leads back to Send")
        XCTAssertFalse(app.buttons["document-review-retry"].exists, "a conflict is not an unreadable page")
        conflict.tap()
        XCTAssertTrue(app.buttons["document-review-send-confirm"].waitForExistence(timeout: 5), "Send Again opens the send sheet")
        app.terminate()
    }

    func testEditedOverallNoteReplacesCachedPreviewBeforeDelivery() {
        let app = launch("send")
        waitForPreview(app)
        let note = app.textFields["document-review-send-note"].exists
            ? app.textFields["document-review-send-note"] : app.textViews["document-review-send-note"]
        for _ in 0..<8 where !note.isHittable { app.swipeDown() }
        XCTAssertTrue(note.waitForExistence(timeout: 5)); note.tap(); note.typeText("check the account rule")
        openPreview(app)
        let json = app.staticTexts["document-review-send-json"]
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "check the account rule"), object: json)
        let result = XCTWaiter.wait(for: [updated], timeout: 5)
        if result != .completed {
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "overall-note-not-in-preview"; shot.lifetime = .keepAlways; add(shot)
        }
        XCTAssertEqual(result, .completed, "note field=\(note.value ?? "nil") preview tail=\(json.label.suffix(240))")
        closePreview(app)
        XCTAssertTrue(app.buttons["document-review-send-copy"].isEnabled)
        app.terminate()
    }

    func testDraftDeleteTargetsAndLocalizedBarCountsKeepHostComments() {
        // The bar counts this review's drafts; earlier reviews' comments are not sent again.
        for (scene, label) in [("empty", "No comments"), ("sent", "No comments"), ("loaded", "1 comment")] {
            let app = launch(scene)
            XCTAssertTrue(app.buttons["document-review-comments"].waitForExistence(timeout: 10))
            XCTAssertEqual(app.buttons["document-review-comments"].label, label)
            showComments(app)
            if scene == "sent" { XCTAssertFalse(app.buttons["document-review-delete-1"].exists) }
            if scene == "loaded" {
                // Comment 1 is the unsent draft; the sent and the saved comments are
                // earlier reviews', unnumbered under Earlier Comments, and offer no Delete.
                let draft = app.buttons["document-review-comment-1"]
                XCTAssertTrue(draft.waitForExistence(timeout: 5))
                waitForStableFrame(draft)
                XCTAssertFalse(app.buttons["document-review-delete-1"].exists, "delete stays out of the card")
                showEarlier(app)
                for kept in ["document-review-sent", "document-review-saved"] {
                    let card = app.staticTexts[kept].firstMatch
                    XCTAssertTrue(card.waitForExistence(timeout: 5))
                    card.press(forDuration: 1.2)
                    XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "document-review-delete-")).firstMatch
                        .waitForExistence(timeout: 1.5), "\(kept) is not a draft")
                    if UIDevice.current.userInterfaceIdiom == .phone, !app.buttons["document-review-comment-1"].exists { showComments(app) }
                }
                waitForStableFrame(draft)
                draft.press(forDuration: 1.2)
                let deletion = app.buttons["document-review-delete-1"]
                XCTAssertTrue(deletion.waitForExistence(timeout: 5))
                let opened = XCTAttachment(screenshot: app.screenshot()); opened.name = "document-review-draft-delete-menu"; opened.lifetime = .keepAlways; add(opened)
                deletion.tap()
                XCTAssertTrue(app.staticTexts["document-review-sent"].firstMatch.exists)
                XCTAssertTrue(app.staticTexts["document-review-saved"].firstMatch.exists)
                XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "document-review-delete-")).firstMatch.exists)
            }
            app.terminate()
        }
        let retry = launch("retry-refused")
        showComments(retry)
        let again = retry.buttons["document-review-send-again"]
        XCTAssertTrue(again.waitForExistence(timeout: 10))
        // On a phone the retry now sits in the comments sheet.
        expandPhoneCommentsSheet(retry, settling: again)
        XCTAssertGreaterThanOrEqual(again.frame.height, 43.99)
        again.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
        XCTAssertTrue(retry.buttons["document-review-arrived"].exists)
        XCTAssertTrue(retry.staticTexts["document-review-error"].label.contains("earlier delivery is still uncertain"))
        retry.buttons["document-review-arrived"].tap()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: retry.buttons["document-review-send-again"])
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
        retry.terminate()
    }

    func testPhoneComposerKeepsReaderAndQuoteVisibleWithoutChangedFailure() {
        let stale = launch("stale")
        showComments(stale)
        XCTAssertTrue(stale.staticTexts["document-review-error"].waitForExistence(timeout: 5))
        stale.terminate()
        let app = launch("composer")
        XCTAssertTrue(app.textFields["document-review-comment-input"].waitForExistence(timeout: 5))
        let reader = app.textViews["document-review-text"]
        XCTAssertTrue(reader.waitForExistence(timeout: 5))
        XCTAssertTrue((reader.value as? String ?? "").contains("per account"))
        XCTAssertTrue(app.staticTexts["per account"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["document-review-error"].exists)
        app.terminate()
    }

    func testHTMLBlankMarkTapKeepsComposerUnchangedAndNextElementStillWorks() {
        let app = launch("mark", kind: "html")
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        // The marker proves the page bridge completed its asynchronous snapshot.
        XCTAssertTrue(app.buttons["document-review-pin-1"].waitForExistence(timeout: 15))
        let composer = app.textFields["document-review-comment-input"]
        let error = app.staticTexts["document-review-error"]
        XCTAssertFalse(composer.exists)
        // Pages start in text selection; arm one element comment the way people do.
        let mark = app.buttons["document-review-mark-element"]
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        // The mark scene arms the viewfinder once the page is ready; arming by
        // tap is testHTMLSelectsTextByDefaultAndMarksOneElementOnRequest's.
        let armed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'On'"), object: mark)
        XCTAssertEqual(XCTWaiter.wait(for: [armed], timeout: 5), .completed, "the mark scene arms once the page is ready")
        // The right page margin stays empty even after composer/keyboard scrolling.
        let blank = web.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: web.frame.width - 4, dy: pageChromeOffset(app, web) + 8))
        blank.tap()
        let failed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: error)
        failed.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [failed], timeout: 1), .completed)
        XCTAssertFalse(composer.exists)
        // The full-width chart spans y=~170...270 in the fixed HTML fixture.
        web.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: web.frame.width / 2, dy: pageChromeOffset(app, web) + 210)).tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap(); composer.typeText("keep this draft")
        dismissComposerKeepingDraft(app)
        web.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: web.frame.width - 4, dy: pageChromeOffset(app, web) + 8)).tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: error)
        changed.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 1), .completed)
        app.buttons["document-review-comment-input-resume"].tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "keep this draft")
        app.terminate()
    }

    /// A picture in a page takes an element comment as a chart does: a JPEG
    /// and an SVG file loaded from beside the page, as in a device review.
    func testHTMLMarksPicturesLoadedBesideThePage() {
        let app = launch("drafts", kind: "pictures")
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        // The marker proves the page bridge completed its asynchronous snapshot.
        XCTAssertTrue(app.buttons["document-review-pin-1"].waitForExistence(timeout: 15))
        let mark = app.buttons["document-review-mark-element"]
        let composer = app.textFields["document-review-comment-input"]
        for alt in ["A dark ridge under a green sky", "Three moons around a ringed planet"] {
            let picture = web.images[alt]
            XCTAssertTrue(picture.waitForExistence(timeout: 10), alt)
            XCTAssertGreaterThan(picture.frame.height, 100, "\(alt) loaded at its size")
            XCTAssertTrue(mark.waitForExistence(timeout: 5))
            mark.tap()
            XCTAssertEqual(mark.value as? String, "On")
            picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(composer.waitForExistence(timeout: 5), "marking \(alt) opens the composer")
            let quote = app.staticTexts["document-review-comment-input-quote"]
            XCTAssertTrue(quote.exists && quote.label.contains(alt), "the comment quotes \(alt): \(quote.label)")
            app.buttons["document-review-comment-input-cancel"].tap()
            XCTAssertTrue(composer.waitForNonExistence(timeout: 5))
        }
        app.terminate()
    }

    /// A page's marking shield takes every touch, so comment mode on a page
    /// starts in text selection; one element is marked only on request.
    func testHTMLSelectsTextByDefaultAndMarksOneElementOnRequest() {
        let app = launch("drafts", kind: "html")
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["document-review-pin-1"].waitForExistence(timeout: 15))
        let mark = app.buttons["document-review-mark-element"]
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        XCTAssertEqual(mark.value as? String, "Off")
        let paragraph = web.staticTexts["Count attempts per account."]
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        paragraph.press(forDuration: 1.2)
        let comment = app.descendants(matching: .any).matching(identifier: "Comment").firstMatch
        // WebKit sometimes selects the word without raising its edit menu
        // (seen 1 run in 2 on iPad 27.0). Tapping the selection raises it,
        // as it does for a person; the press point is still under the selection.
        if !comment.waitForExistence(timeout: 5) { paragraph.tap() }
        XCTAssertTrue(comment.waitForExistence(timeout: 5), "selecting page text offers comment")
        comment.tap()
        let composer = app.textFields["document-review-comment-input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["document-review-comment-input-quote"].label.contains("Count") ||
                      app.staticTexts["document-review-comment-input-quote"].label.contains("attempts") ||
                      app.staticTexts["document-review-comment-input-quote"].label.contains("account"))
        app.buttons["document-review-comment-input-cancel"].tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 5))
        mark.tap()
        XCTAssertEqual(mark.value as? String, "On")
        XCTAssertTrue(app.buttons["document-review-comments"].label.contains("Tap an element"))
        // The full-width chart spans y=~170...270 in the fixed HTML fixture.
        web.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: web.frame.width / 2, dy: pageChromeOffset(app, web) + 210)).tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        // The bar (and its element button) hides while the composer is open.
        app.buttons["document-review-comment-input-cancel"].tap()
        XCTAssertTrue(composer.waitForNonExistence(timeout: 5))
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        XCTAssertEqual(mark.value as? String, "Off", "one element per request")
        app.terminate()
    }

    /// Peer H-05 r4: text typed into a page's field is the person's own.
    /// Selecting it raises the system edit menu without Comment; once the
    /// field lets go, page text offers Comment again.
    func testSelectionInsideAPageTextFieldOffersNoComment() {
        let app = launch("drafts", kind: "html")
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["document-review-pin-1"].waitForExistence(timeout: 15))
        let field = web.textFields["Email address"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("typed words")
        field.doubleTap()
        let copy = app.descendants(matching: .any).matching(identifier: "Copy").firstMatch
        if !copy.waitForExistence(timeout: 5) { field.tap() }
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "the field's selection raises the edit menu")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "Comment").firstMatch.exists,
                       "a selection inside a field is not offered as a page comment")
        let paragraph = web.staticTexts["Count attempts per account."]
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        paragraph.tap()
        paragraph.press(forDuration: 1.2)
        let comment = app.descendants(matching: .any).matching(identifier: "Comment").firstMatch
        if !comment.waitForExistence(timeout: 5) { paragraph.tap() }
        XCTAssertTrue(comment.waitForExistence(timeout: 5), "page text offers comment once the field lets go")
        app.terminate()
    }

    /// Past a review limit the document still reads in the plain viewer and the
    /// comment control is one quiet line: never a spinner, an error or a Retry.
    func testOverLimitDocumentsReadWithAQuietCommentLine() {
        // An over-256 KB log: the plain viewer holds the whole file as one
        // accessibility value, and every XCUI query then takes 25–30 s (an
        // external AX snapshot takes 2 s). Capture it for the visual review
        // without queries; its line is covered host-free in DocumentReviewTests.
        for kind in ["large-log"] {
            let app = launch("drafts", kind: kind, waitsForChrome: false)
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "render \(kind)")], timeout: 8)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "document-review-over-limit-" + kind; attachment.lifetime = .keepAlways; add(attachment)
            app.terminate()
        }
        let cases = [("long-markdown", "This document is too long to comment on", "Paragraph 1 of"),
                     ("large-html", "Comments aren't available for files over 256 KB", "Build report"),
                     // Under 256 KB, but past the page script's 1,024 blocks/elements.
                     ("many-blocks-html", "This document is too long to comment on", "Link index")]
        for (kind, line, text) in cases {
            let app = launch("drafts", kind: kind)
            let quiet = app.descendants(matching: .any)["document-review-unavailable"]
            // A 256 KB page's accessibility tree makes each query slow on a loaded simulator.
            XCTAssertTrue(quiet.waitForExistence(timeout: 60), "\(kind) has no quiet comment line")
            XCTAssertEqual(quiet.label, line, kind)
            XCTAssertFalse(app.buttons["document-review-bar-send"].exists, kind)
            XCTAssertFalse(app.buttons["document-review-retry"].exists, kind)
            XCTAssertFalse(app.descendants(matching: .any)["document-review-open-failure"].exists, kind)
            if UIDevice.current.userInterfaceIdiom == .pad { XCTAssertFalse(app.otherElements["document-review-rail"].exists, kind) }
            if kind.hasSuffix("-html") {
                XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10))
            } else {
                // The plain viewer, not the review text view.
                XCTAssertFalse(app.textViews["document-review-text"].exists, kind)
            }
            let content = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
            XCTAssertTrue(content.waitForExistence(timeout: 10), "\(kind) content is not readable")
            let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "document-review-over-limit-" + kind; attachment.lifetime = .keepAlways; add(attachment)
            app.terminate()
        }
    }
    func testEveryDocumentKindOpensTheExistingViewer() {
        for kind in ["markdown", "source", "html", "forwarded", "text", "code"] {
            let app = launch("drafts", kind: kind)
            XCTAssertTrue(app.buttons["document-review-bar-send"].waitForExistence(timeout: 10))
            if kind == "html" || kind == "forwarded" { XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10)) }
            else { XCTAssertTrue(app.textViews["document-review-text"].waitForExistence(timeout: 10)) }
            // The draft is on the page: its marker proves the review attached to this viewer
            // (iPad once rendered pages without ever attaching the page bridge).
            XCTAssertTrue(app.buttons["document-review-pin-1"].waitForExistence(timeout: 15), "\(kind) has no comment marker")
            let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "document-review-kind-" + kind; attachment.lifetime = .keepAlways; add(attachment)
            app.terminate()
        }
    }
    func testAgentCenterOffHidesControlsWithPositiveControlsForIdenticalQueries() {
        let enabled = launch("drafts")
        XCTAssertTrue(enabled.buttons["document-review-bar-send"].waitForExistence(timeout: 10))
        XCTAssertTrue(enabled.buttons["document-review-comments"].exists)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(enabled.otherElements["document-review-rail"].exists)
        }
        XCTAssertTrue(markControl(enabled).waitForExistence(timeout: 5))
        enabled.terminate()
        let composing = launch("composer")
        XCTAssertTrue(composing.textFields["document-review-comment-input"].waitForExistence(timeout: 5))
        composing.terminate()
        let disabled = launch("agent-off")
        XCTAssertTrue(disabled.buttons["artifacts-refresh"].exists)
        XCTAssertFalse(disabled.buttons["document-review-bar-send"].exists)
        XCTAssertFalse(disabled.buttons["document-review-comments"].exists)
        XCTAssertFalse(disabled.textFields["document-review-comment-input"].exists)
        XCTAssertFalse(disabled.buttons["document-review-mode"].exists)
        if UIDevice.current.userInterfaceIdiom == .pad { XCTAssertFalse(disabled.otherElements["document-review-rail"].exists) }
        disabled.terminate()
    }
    func testSystemCommentMenuDisappearsWithAgentCenterOff() {
        let enabled = launch("drafts", kind: "text")
        let reader = enabled.textViews.firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 10))
        reader.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 64, dy: pageChromeOffset(enabled, reader) + 24)).press(forDuration: 1.2)
        let positive = enabled.descendants(matching: .any).matching(identifier: "Comment").firstMatch
        XCTAssertTrue(positive.waitForExistence(timeout: 5))
        let copy = enabled.descendants(matching: .any).matching(identifier: "Copy").firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertLessThan(abs(positive.frame.midY - copy.frame.midY), max(positive.frame.height, copy.frame.height), "Comment must be beside Copy")
        enabled.terminate()
        let disabled = launch("agent-off", kind: "text")
        let reading = disabled.textViews.firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        reading.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 64, dy: pageChromeOffset(disabled, reading) + 24)).press(forDuration: 1.2)
        let absent = disabled.descendants(matching: .any).matching(identifier: "Comment").firstMatch
        XCTAssertTrue(disabled.descendants(matching: .any).matching(identifier: "Copy").firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(absent.exists)
        disabled.terminate()
    }

    func testSourceAndRenderedModesKeepTheSameComment() {
        let app = launch("drafts")
        showComments(app)
        XCTAssertTrue(app.buttons["document-review-source"].waitForExistence(timeout: 10))
        app.buttons["document-review-source"].tap()
        if UIDevice.current.userInterfaceIdiom == .phone { app.navigationBars["Comments"].buttons["Close"].tap() }
        XCTAssertTrue(app.textViews["document-review-text"].waitForExistence(timeout: 5))
        showComments(app)
        XCTAssertTrue(app.buttons["document-review-comment-1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["The code counts by address today. Which do you mean?"].exists)
        app.terminate()
    }

    func testCommentModeSurvivesARealTabSwitchAndRemainsPerTab() {
        let app = launch("tabs")
        let mode = app.buttons["document-review-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 10))
        XCTAssertTrue((mode.value as? String ?? "").contains("Off"))
        mode.tap()
        func select(_ id: String) {
            if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["artifacts-overview-back"].tap() }
            let tab = app.buttons["artifacts-tab-" + id]
            XCTAssertTrue(tab.waitForExistence(timeout: 5)); tab.tap()
            XCTAssertTrue(mode.waitForExistence(timeout: 5))
        }
        select("second-review-fixture")
        XCTAssertTrue((mode.value as? String ?? "").contains("Off"))
        select("document-review-fixture")
        XCTAssertTrue((mode.value as? String ?? "").contains("On"))
        XCTAssertTrue(app.buttons["document-review-comments"].exists)
        app.terminate()
    }

    /// Run this on iPhone portrait and iPad landscape. These names mirror the approved mockup sections.
    func testApprovedCompactChromeFramesAndModeRoundTrip() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad-landscape" : "iphone-portrait"
        func capture(_ app: XCUIApplication, _ name: String) {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = "chrome-042-\(device)-\(name)"; image.lifetime = .keepAlways; add(image)
        }
        for (kind, section) in [("html", "01-page"), ("markdown", "02-document")] {
            let app = launch("reading", kind: kind)
            let mode = app.buttons["document-review-mode"]
            XCTAssertTrue(mode.waitForExistence(timeout: 10))
            XCTAssertTrue((mode.value as? String ?? "").contains("Off"))
            XCTAssertFalse(app.buttons["document-review-pin-1"].exists)
            if UIDevice.current.userInterfaceIdiom == .phone {
                XCTAssertTrue(app.buttons["artifacts-refresh"].exists)
            }
            capture(app, section + "-mode-off-badge")
            mode.tap()
            // The value follows the toggle a moment later (gate37 iPad read it as "Off" at once).
            let on = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'On'"), object: mode)
            XCTAssertEqual(XCTWaiter.wait(for: [on], timeout: 5), .completed, "Comment mode turns on")
            XCTAssertTrue(app.buttons["document-review-comments"].waitForExistence(timeout: 10))
            if UIDevice.current.userInterfaceIdiom == .pad { XCTAssertTrue(app.otherElements["document-review-rail"].exists) }
            capture(app, section + "-mode-on" + (UIDevice.current.userInterfaceIdiom == .pad ? "-06-comments-rail" : "-review-toolbar"))
            mode.tap()
            // The iPad comments inspector animates closed.
            XCTAssertTrue(app.buttons["document-review-comments"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["artifacts-refresh"].exists)
            // Back while editing cancels in place and retains this tab.
            app.buttons["artifacts-address"].tap()
            XCTAssertTrue(app.textFields["artifacts-address-field"].waitForExistence(timeout: 5))
            capture(app, "04-address-selected-suggestions")
            app.buttons["artifacts-address-cancel"].tap()
            XCTAssertTrue(app.buttons["artifacts-address"].exists)
            app.buttons["artifacts-tab-menu"].tap()
            XCTAssertTrue(app.buttons["Copy Path"].waitForExistence(timeout: 5))
            capture(app, "04-tab-menu-footnote-" + kind)
            app.terminate()
        }
        for (scene, label) in [("unreadable", "cannot-read-retry"), ("changed", "page-changed-review-changes"), ("offline", "comments-not-loaded"), ("pending-delivery", "send-waiting-confirm"), ("reading-problem", "off-problem-dot")] {
            let app = launch(scene, kind: "text")
            XCTAssertTrue(app.buttons["document-review-mode"].waitForExistence(timeout: 10))
            let action = scene == "unreadable" ? "document-review-retry" : scene == "changed" ? "document-review-comparison" : scene == "offline" ? "document-review-load-pending" : scene == "pending-delivery" ? "document-review-pending-delivery-action" : nil
            if let action { XCTAssertTrue(app.buttons[action].waitForExistence(timeout: 5)) }
            capture(app, "03-problem-" + label)
            app.terminate()
        }
        for scene in ["reading", "drafts"] {
            let app = launch(scene, kind: "text")
            let reader = app.textViews["document-review-text"]
            XCTAssertTrue(reader.waitForExistence(timeout: 10))
            reader.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 70, dy: pageChromeOffset(app, reader) + 24)).press(forDuration: 1.2)
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "Copy").firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "Comment").firstMatch.exists, scene == "drafts")
            capture(app, "05-selection-comment-" + (scene == "drafts" ? "on" : "off"))
            app.terminate()
        }
    }

    /// Scrolls the composer's quote viewport until at least a line of the quote
    /// shows inside it. A quote laid out outside the viewport can still be
    /// "hittable" through its visible sliver, so check the overlap itself.
    /// The broken layout centred an overflowing quote box in its viewport: its
    /// first line sat above the viewport, its end below, and it could not scroll.
    /// At rest the content starts at the viewport's top; swiping brings the
    /// quote's end inside it. Call before anything scrolls the viewport.
    private func revealQuote(_ quote: XCUIElement, in context: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(quote.exists, file: file, line: line)
        waitForStableFrame(context)
        // The single-line location uses precisely the quote's mono-10 style.
        // Its element height supplies an actual scaled line, independent of the
        // quote's wrapping/three-line limit and without a fixed point threshold.
        let location = context.staticTexts.matching(identifier: quote.identifier.replacingOccurrences(of: "-quote", with: "-location")).firstMatch
        XCTAssertTrue(location.exists, "fixture needs a single-line location to measure the quote's font", file: file, line: line)
        let quoteLineHeight = location.frame.height
        XCTAssertGreaterThan(quoteLineHeight, 0, file: file, line: line)
        XCTAssertGreaterThanOrEqual(quote.frame.height, quoteLineHeight - 0.5, file: file, line: line)
        XCTAssertGreaterThanOrEqual(quote.frame.minY, context.frame.minY - 0.5,
            "at rest the quote's first line \(quote.frame) starts above the viewport \(context.frame)", file: file, line: line)
        XCTAssertLessThanOrEqual(quote.frame.minY + quoteLineHeight, context.frame.maxY + 0.5,
            "at rest a full first quote line (\(quoteLineHeight) pt) must fit in \(context.frame); quote: \(quote.frame)", file: file, line: line)
        func shown() -> CGFloat { min(quote.frame.maxY, context.frame.maxY) - max(quote.frame.minY, context.frame.minY) }
        // Short of room, the composer puts the quote first and its location line
        // under it (ReviewComposerLayout.quoteFirst). The scroll's end then shows
        // that line whole, and the quote's end fills all the room left above it,
        // which at the largest size is less than a whole line box.
        let locationFollows = location.frame.minY >= quote.frame.maxY - 0.5
        func reached() -> Bool {
            guard quote.frame.maxY <= context.frame.maxY + 0.5 else { return false }
            guard locationFollows else { return shown() >= quoteLineHeight - 0.5 }
            let gap = location.frame.minY - quote.frame.maxY
            let room = context.frame.height - location.frame.height - gap
            return location.frame.maxY <= context.frame.maxY + 0.5 && room > 0 && shown() >= min(quoteLineHeight, room) - 0.5
        }
        var swipes = 0
        // A finger's drag inside the viewport, by coordinates: at the largest
        // text size with the keyboard up, XCUITest reports this nested scroll
        // view's visible frame as empty and refuses an element swipe, though
        // the recording shows it on screen and scrolling (iPad, iOS 27).
        func drag() {
            context.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
                .press(forDuration: 0.05, thenDragTo: context.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        while !reached(), swipes < 6 { drag(); swipes += 1 }
        XCTAssertTrue(reached(), "the quote's end \(quote.frame) stays outside its viewport \(context.frame) after \(swipes) swipe(s); location \(location.frame)",
                      file: file, line: line)
    }
}
