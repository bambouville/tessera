import XCTest

/// Coordinator-run screenshots and interaction checks. The harness has no
/// transport, listener, host registration or persistent draft file.
final class ChangesetReviewProbe: XCTestCase {
    // Tests keep going after a failed check (XCTest's default): one run should
    // report every problem it can reach. A hard dependency uses XCTUnwrap.
    /// A sheet still moving to its detent reports where it is mid-flight
    /// (e30 iPhone, under load: line 5 measured under a sheet still sliding down).
    private func waitUntilAtRest(_ element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 5) {
        var last = element.frame
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = app.staticTexts["no-such-element"].waitForExistence(timeout: 0.3)
            let now = element.frame
            if now == last { return }
            last = now
        }
    }

    private func launch(_ scene: String, keyboard: Bool = false, ignoresKeyboard: Bool = false, largestText: Bool = false, holdsPages: Bool = false, landscape: Bool = false, wrap: Bool? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if let wrap { app.launchEnvironment["TESSERA_CHANGESET_WRAP"] = wrap ? "1" : "0" }
        // The lane's expected-failure run of the D-10 probes (TEST_RUNNER_ prefix).
        if ProcessInfo.processInfo.environment["TESSERA_PROBE_LEGACY_LONG_TEXT"] == "1" {
            app.launchEnvironment["TESSERA_CHANGESET_LEGACY_LONG_TEXT"] = "1"
        }
        if ProcessInfo.processInfo.environment["TESSERA_PROBE_LEGACY_LONG_LINES"] == "1" {
            app.launchEnvironment["TESSERA_CHANGESET_LEGACY_LONG_LINES"] = "1"
        }
        if largestText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launchEnvironment["TESSERA_CHANGESET_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_CHANGESET_SCENE"] = scene
        if holdsPages { app.launchEnvironment["TESSERA_CHANGESET_HOLD_PAGES"] = "1" }
        if keyboard { app.launchEnvironment["TESSERA_CHANGESET_KEYBOARD"] = "1" }
        if ignoresKeyboard { app.launchEnvironment["TESSERA_CHANGESET_IGNORE_KEYBOARD"] = "1" }
        if UIDevice.current.userInterfaceIdiom == .pad || landscape { XCUIDevice.shared.orientation = .landscapeLeft }
        else { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        // The header's refresh button is in every state; the review's root
        // container merges into the tab content's identical frame.
        XCTAssertTrue(app.buttons["artifacts-refresh"].waitForExistence(timeout: 15))
        return app
    }

    private var wide: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func composerPresentation(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[wide ? "changeset-comment-input-card" : "changeset-comment-input-sheet"]
    }

    private func toolbarSend(_ app: XCUIApplication) -> XCUIElement {
        app.buttons[wide ? "changeset-send" : "changeset-review-bar-send"]
    }

    private func lineHeading(_ start: Int, end: Int? = nil) -> String {
        if let end {
            return wide ? "Comment on lines \(start)–\(end)" : "plain.txt:\(start)–\(end)"
        }
        return wide ? "Comment on line \(start)" : "plain.txt:\(start)"
    }

    func testLargeOrdinaryDiffOpensDirectlyAndScrolls() {
        // Compact iPhone uses unified rows for both preferences; landscape iPad
        // exercises unified and true split rows with the file list hidden.
        for scene in ["large-diff", "large-diff-split"] {
            let app = launch(scene, holdsPages: true)
            defer { app.terminate() }
            XCTAssertFalse(app.buttons["Show Diff"].exists)
            XCTAssertTrue(app.staticTexts["added line 1"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts["added line 40000"].exists, "the fixture must start with page one")
            let before = XCTAttachment(screenshot: app.screenshot())
            before.name = scene + "-first-page"; before.lifetime = .keepAlways; add(before)
            let end = app.buttons["changeset-probe-page-end"]
            XCTAssertTrue(end.waitForExistence(timeout: 5))
            // Exact viewport preservation is asserted on phones. On a landscape
            // iPad a far programmatic jump over thousands of lazy rows lands on
            // estimated heights and an append re-estimates the rows above it,
            // shifting the landing by a row or more (SwiftUI; a reader's own
            // scroll keeps its place through the scrollPosition binding). There
            // the probe covers paging to the end; append feel is a device check.
            let exact = UIDevice.current.userInterfaceIdiom == .phone
            for _ in 0..<10 {
                guard let count = Int(end.value as? String ?? "") else { XCTFail("missing loaded row count"); break }
                end.tap() // Real scrollTo reaches the loaded edge and triggers paging.
                if count == 40_000 { break }
                let loading = app.descendants(matching: .any).matching(identifier: "changeset-loading-more").firstMatch
                XCTAssertTrue(loading.waitForExistence(timeout: 3))
                let anchor = app.staticTexts["added line \(count)"]
                if exact { XCTAssertTrue(anchor.isHittable) }
                let y = anchor.frame.minY
                // Release only after observing loading and the old edge. A
                // fixed 400 ms minimum delay alone can elapse during XCUITest's
                // wait for app idle, before it starts querying accessibility.
                XCTAssertEqual(end.value as? String, String(count))
                app.buttons["changeset-probe-release-page"].tap()
                let appended = NSPredicate { _, _ in Int(end.value as? String ?? "").map { $0 > count } == true }
                expectation(for: appended, evaluatedWith: nil)
                waitForExpectations(timeout: 10)
                if exact {
                    XCTAssertTrue(anchor.isHittable, "append must keep the visible old page edge")
                    XCTAssertEqual(anchor.frame.minY, y, accuracy: 2, "append must preserve viewport position")
                }
            }
            XCTAssertEqual(end.value as? String, "40000")
            // A far jump lands on estimated row heights; the second lands
            // exactly, with the rows around the edge realized.
            end.tap(); end.tap()
            let last = app.staticTexts["added line 40000"]
            XCTAssertTrue(last.waitForExistence(timeout: 5))
            XCTAssertTrue(last.isHittable)
            let after = XCTAttachment(screenshot: app.screenshot())
            after.name = scene + "-last-line"; after.lifetime = .keepAlways; add(after)
        }
    }

    /// End before the whole file is read (peer r8 D-11: End seemed to do nothing for ~20 s
    /// while pages were read). The diff follows to the end read so far, where "Reading
    /// changes" shows the wait, after every page; then it lands on the file's last row.
    func testEndBeforeEveryPageIsReadFollowsTheReadThenLandsOnTheLastRow() {
        let app = launch("large-diff", holdsPages: true)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["added line 1"].waitForExistence(timeout: 5))
        let jump = app.buttons["changeset-probe-jump-end"], end = app.buttons["changeset-probe-page-end"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        let loading = app.descendants(matching: .any).matching(identifier: "changeset-loading-more").firstMatch
        func waitIsOnScreen(_ step: String) {
            XCTAssertTrue(loading.waitForExistence(timeout: 3), "\(step): no \"Reading changes\" near the reader")
            XCTAssertTrue(window.contains(CGPoint(x: loading.frame.midX, y: loading.frame.midY)), "\(step): the wait is off screen at \(loading.frame)")
        }
        jump.tap()
        waitIsOnScreen("End")
        let first = XCTAttachment(screenshot: app.screenshot()); first.name = "end-follows-first-page"; first.lifetime = .keepAlways; add(first)
        for page in 1...12 {
            guard let count = Int(end.value as? String ?? ""), count < 40_000 else { break }
            app.buttons["changeset-probe-release-page"].tap()
            let appended = NSPredicate { _, _ in Int(end.value as? String ?? "").map { $0 > count } == true }
            expectation(for: appended, evaluatedWith: nil)
            waitForExpectations(timeout: 10)
            if Int(end.value as? String ?? "") ?? 0 < 40_000 { waitIsOnScreen("page \(page)") }
        }
        XCTAssertEqual(end.value as? String, "40000")
        let last = app.staticTexts["added line 40000"]
        XCTAssertTrue(last.waitForExistence(timeout: 5), "End did not land on the last row")
        XCTAssertTrue(last.isHittable)
        let landed = XCTAttachment(screenshot: app.screenshot()); landed.name = "end-lands-on-last-line"; landed.lifetime = .keepAlways; add(landed)
    }

    func testReplacementSplitPagesKeepLoadingWhileFillingExistingRows() {
        let app = launch("replacement-diff-split")
        defer { app.terminate() }
        let end = app.buttons["changeset-probe-page-end"]
        XCTAssertTrue(end.waitForExistence(timeout: 5))
        // Compact iPhone uses unified rows, so every append advances the end.
        if UIDevice.current.userInterfaceIdiom == .phone {
            for _ in 0..<20 {
                let count = Int(end.value as? String ?? "") ?? 0
                if count == 40_000 { break }
                end.tap()
                expectation(for: NSPredicate { _, _ in end.isEnabled && (Int(end.value as? String ?? "") ?? 0) > count }, evaluatedWith: nil)
                waitForExpectations(timeout: 15)
            }
            XCTAssertEqual(end.value as? String, "40000")
            return
        }
        // Reach all deletion rows, then stay at their end. On iPad the next
        // addition pages fill existing cells and publish no new row IDs.
        for _ in 0..<10 {
            let count = Int(end.value as? String ?? "") ?? 0
            if count >= 20_000 { break }
            end.tap()
            expectation(for: NSPredicate { _, _ in end.isEnabled && (Int(end.value as? String ?? "") ?? 0) > count }, evaluatedWith: nil)
            waitForExpectations(timeout: 15)
        }
        XCTAssertGreaterThanOrEqual(Int(end.value as? String ?? "") ?? 0, 20_000)
        end.tap()
        // No more taps: a single visibility event must drive the remaining
        // pages, including successive zero-row split publications.
        expectation(for: NSPredicate { _, _ in end.value as? String == "40000" && end.isEnabled }, evaluatedWith: nil)
        waitForExpectations(timeout: 20)
        end.tap()
        XCTAssertTrue(app.staticTexts["new line 20000"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["new line 20000"].isHittable)
        XCTAssertFalse(app.buttons["changeset-more"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "replacement-split-complete"; shot.lifetime = .keepAlways; add(shot)
    }

    func testFullFileRowsSurviveBackgroundAndReturnToChangesOnly() {
        let app = launch("gap")
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["line 6"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["line 1"].exists)
        // The phone toggles Full File in the file menu. On iPad the view
        // menu contains the two presentation choices.
        func showFullFile(_ full: Bool) {
            if UIDevice.current.userInterfaceIdiom == .phone {
                app.buttons["changeset-file-options"].tap()
                let toggle = app.buttons["Full File"].firstMatch
                if toggle.waitForExistence(timeout: 2) { toggle.tap() }
                else { app.switches["Full File"].firstMatch.tap() }
            } else {
                app.buttons["changeset-view-options"].tap()
                app.buttons[full ? "Full File" : "Changes Only"].firstMatch.tap()
            }
        }
        showFullFile(true)
        XCTAssertTrue(app.staticTexts["line 1"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.staticTexts["line 1"].waitForExistence(timeout: 5))
        showFullFile(false)
        let collapsed = NSPredicate(format: "exists == false")
        expectation(for: collapsed, evaluatedWith: app.staticTexts["line 1"])
        waitForExpectations(timeout: 5)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "changeset-mode-after-resume"; capture.lifetime = .keepAlways; add(capture)
    }

    /// A phone has one bar under the thumb (changeset-review B3): file
    /// steppers, the comment count and Send in one row. On its side
    /// (~400 pt of height) that row still leaves the diff its lines.
    func testPhoneKeepsOneBarUnderTheThumbInBothOrientations() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "a regular iPad puts change stepping and Send in the toolbar")
        for landscape in [false, true] {
            let app = launch("unified", landscape: landscape)
            defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
            let send = toolbarSend(app)
            XCTAssertTrue(send.waitForExistence(timeout: 10))
            XCTAssertTrue(app.otherElements["changeset-navigation"].exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "changeset-review-bar-agent").firstMatch.exists,
                           "the agent is chosen in the send sheet")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "changeset-phone-" + (landscape ? "landscape" : "portrait"); shot.lifetime = .keepAlways; add(shot)
            let next = app.buttons["Previous File"].firstMatch, file = app.buttons["Next File"].firstMatch
            let comments = app.buttons["changeset-review-comments"]
            XCTAssertTrue(next.isHittable && file.isHittable && comments.isHittable)
            for control in [next, file, comments] {
                XCTAssertLessThan(abs(control.frame.midY - send.frame.midY), 12, "one row: \(control.frame) \(send.frame)")
            }
            // At least three diff lines sit wholly between the header and the bar.
            let header = app.buttons["changeset-file-options"].frame
            let shown = ["one", "two", "TWO", "three", "more", "four"].filter { text in
                let line = app.staticTexts[text].firstMatch
                return line.exists && line.frame.minY >= header.maxY && line.frame.maxY <= send.frame.minY
            }
            XCTAssertGreaterThanOrEqual(shown.count, 3, "visible lines: \(shown)")
        }
    }

    func testAgentCenterOffKeepsNavigationWithRestoredComposer() {
        let app = launch("agent-off-composer")
        defer { app.terminate() }
        XCTAssertFalse(app.textFields["changeset-comment-input"].exists)
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(app.otherElements["changeset-navigation"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Next File"].firstMatch.exists)
            XCTAssertFalse(app.buttons["Next Change"].firstMatch.exists, "‹ › covers phone stepping; ↑ ↓ repeated it")
        } else {
            app.buttons["changeset-file-options"].tap()
            XCTAssertTrue(app.buttons["Next File"].firstMatch.exists)
        }
    }

    func testIPadToolbarControlsTheInspectorAndStartsReviewDelivery() throws {
        try XCTSkipUnless(wide, "wide iPad toolbar")
        let app = launch("unified")
        defer { app.terminate() }
        let comments = app.buttons["changeset-review-comments"]
        let foldInspector = app.buttons["changeset-comments-fold"]
        let options = app.buttons["changeset-view-options"]
        let send = toolbarSend(app)
        XCTAssertTrue(comments.waitForExistence(timeout: 5))
        XCTAssertTrue(foldInspector.waitForExistence(timeout: 5))
        XCTAssertEqual(send.label, "Send Review")
        XCTAssertLessThan(abs(comments.frame.midY - send.frame.midY), 4)
        XCTAssertLessThan(abs(options.frame.midY - send.frame.midY), 4)
        comments.tap()
        XCTAssertTrue(foldInspector.waitForNonExistence(timeout: 5))
        options.tap()
        let split = app.buttons["Side by Side"].firstMatch
        XCTAssertTrue(split.waitForExistence(timeout: 5))
        split.tap()
        let files = app.descendants(matching: .any)["changeset-file-list"].firstMatch
        XCTAssertTrue(files.waitForNonExistence(timeout: 5))
        app.buttons["changeset-toggle-files"].tap()
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        send.tap()
        XCTAssertTrue(app.buttons["changeset-send-confirm"].waitForExistence(timeout: 5))
    }

    func testFirstNoAgentPreviewAllowsNoteOnlyAndDisablesEmptyCopy() {
        let app = launch("no-agent")
        defer { app.terminate() }
        toolbarSend(app).tap()
        let copy = app.buttons["changeset-send-copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertFalse(copy.isEnabled)
        XCTAssertTrue(app.staticTexts["Add a comment or note first"].exists)
        let note = app.textFields["changeset-send-note"].exists
            ? app.textFields["changeset-send-note"] : app.textViews["changeset-send-note"]
        note.tap(); note.typeText("please check this")
        let previewRow = app.buttons["changeset-send-preview"]
        for _ in 0..<8 where !previewRow.isHittable { app.swipeUp() }
        previewRow.tap()
        let preview = app.staticTexts["changeset-send-json"]
        let valid = NSPredicate(format: "label CONTAINS %@", "please check this")
        expectation(for: valid, evaluatedWith: preview)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(preview.label.contains("\"comments\":[]"))
        app.navigationBars["Preview"].buttons.matching(
            NSPredicate(format: "label == %@ OR label == %@", "Send Review", "Back")
        ).firstMatch.tap()
        XCTAssertTrue(copy.isEnabled)
        XCTAssertFalse(app.staticTexts["This review is too large to send"].exists)
    }

    /// CS-25: the long file lives on a pushed page, with Copy in the form
    /// and Send in the toolbar, at the largest accessibility text size.
    func testSendFormKeepsLongPreviewOnPushedPageAtLargestAccessibilityTextSize() {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launchEnvironment["TESSERA_CHANGESET_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_CHANGESET_SCENE"] = "send"
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        else { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        defer { app.terminate() }
        let copy = app.buttons["changeset-send-copy"], send = app.buttons["changeset-send-confirm"]
        XCTAssertTrue(send.waitForExistence(timeout: 15))
        XCTAssertTrue(send.isHittable, "Send \(send.frame) in the toolbar")
        let form = XCTAttachment(screenshot: app.screenshot())
        form.name = "changeset-send-form-ax-xxxl"; form.lifetime = .keepAlways; add(form)
        // The form is a lazy list: at this size the Preview row starts below
        // the fold and joins the accessibility tree once scrolled to.
        let previewRow = app.buttons["changeset-send-preview"]
        for _ in 0..<8 where !previewRow.exists { app.swipeUp() }
        XCTAssertTrue(previewRow.exists)
        XCTAssertFalse(app.staticTexts["changeset-send-json"].exists)
        for _ in 0..<8 where !copy.isHittable { app.swipeUp() }
        XCTAssertTrue(copy.isHittable)
        for _ in 0..<8 where !previewRow.isHittable { app.swipeDown() }
        previewRow.tap()
        let json = app.staticTexts["changeset-send-json"]
        XCTAssertTrue(json.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(json.frame.maxY, app.windows.firstMatch.frame.maxY)
        app.navigationBars["Preview"].buttons.matching(
            NSPredicate(format: "label == %@ OR label == %@", "Send Review", "Back")
        ).firstMatch.tap()
        XCTAssertTrue(send.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "cs25-send-ax5"; shot.lifetime = .keepAlways; add(shot)
    }

    /// Tapping a code row extends a restored range without losing its draft.
    func testTappingAnotherLineExtendsTheOpenComposersRange() {
        let app = launch("composer")
        defer { app.terminate() }
        let location = app.staticTexts["changeset-comment-input-location"]
        XCTAssertTrue(location.waitForExistence(timeout: 10))
        XCTAssertEqual(location.label, lineHeading(2))
        let presentation = composerPresentation(app)
        XCTAssertTrue(presentation.exists)
        if UIDevice.current.userInterfaceIdiom == .phone {
            // The keyboard lifts a phone's sheet over the whole review; lowering
            // it to half height, as a person would, puts the lines back above it.
            lowerPhoneComposer(presentation, in: app)
        }
        // plain.txt's new side: one, TWO (quoted), three, more, four. A phone
        // taps line 3: the lowered sheet leaves line 4 only ~15 pt clear, so
        // its tap was decided by sub-point layout (gate34 missed, gate35 hit).
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let (target, number) = phone ? ("three", 3) : ("one", 1)
        let lineText = app.descendants(matching: .any)["changeset-diff"].staticTexts[target].firstMatch
        XCTAssertTrue(lineText.waitForExistence(timeout: 5))
        // Check that the target is on screen and clear of the composer. A
        // coordinate tap also works behind the interactive phone sheet.
        let line = lineText.frame
        XCTAssertTrue(app.frame.contains(line), "line \(number) is on screen: \(line)")
        XCTAssertTrue(isClear(line, of: presentation), "line \(number) is clear of the composer: \(line) vs \(presentation.frame)")
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists { XCTAssertLessThan(line.maxY, keyboard.frame.minY, "line \(number) is above the keyboard") }
        lineText.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let expectedHeading = lineHeading(min(2, number), end: max(2, number))
        let extended = NSPredicate { _, _ in location.exists && location.label == expectedHeading }
        // (File comments, "Comment on File", show the path alone: testFileCommentNamesTheFileWithoutALine.)
        expectation(for: extended, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(presentation.exists, "the composer stays open while the range grows")
        XCTAssertEqual(app.textFields["changeset-comment-input"].value as? String, "Keep this change scoped to the first request.")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-range-extended"; shot.lifetime = .keepAlways; add(shot)
    }

    /// Peer C-02 as a person does it: a tap on a line opens the composer, it
    /// sits a while with its field focused, then a tap on another line extends
    /// the range. (The test above starts from a composer restored at launch.)
    func testLineTapOpensComposerAndALaterTapExtendsIt() throws {
        let app = launch("unified")
        defer { app.terminate() }
        let diff = app.descendants(matching: .any)["changeset-diff"]
        let two = diff.staticTexts["TWO"].firstMatch
        XCTAssertTrue(two.waitForExistence(timeout: 10))
        two.tap()
        let location = app.staticTexts["changeset-comment-input-location"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertEqual(location.label, lineHeading(2))
        let field = app.textFields["changeset-comment-input"]
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
        XCTAssertEqual(XCTWaiter().wait(for: [focused], timeout: 5), .completed, "the composer opens focused")
        // The peer's composer sat for 40 s before the second tap; the
        // harness's failures came after 13–28 s.
        _ = app.staticTexts["no-such-element"].waitForExistence(timeout: 20)
        let presentation = composerPresentation(app)
        XCTAssertTrue(presentation.exists, "still open after idling")
        if UIDevice.current.userInterfaceIdiom == .phone { lowerPhoneComposer(presentation, in: app) }
        // The farthest line a person can see: on a phone the lowered sheet
        // can cover line 5 (gate30, gate33: sheet top 426 over line 5 at 440).
        let target = [("four", 5), ("more", 4), ("three", 3)].first { text, _ in
            let frame = diff.staticTexts[text].firstMatch.frame
            let keyboard = app.keyboards.firstMatch
            return !frame.isEmpty && app.frame.contains(frame) && isClear(frame, of: presentation)
                && (!keyboard.exists || frame.maxY < keyboard.frame.minY)
        }
        let (text, number) = try XCTUnwrap(target, "no line below TWO is clear of the composer \(presentation.frame)")
        if wide {
            XCTAssertGreaterThanOrEqual(presentation.frame.minY, two.frame.maxY - 1)
            XCTAssertGreaterThanOrEqual(diff.staticTexts[text].firstMatch.frame.minY, presentation.frame.maxY - 1)
        }
        diff.staticTexts[text].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let expectedHeading = lineHeading(2, end: number)
        let extended = NSPredicate { _, _ in location.exists && location.label == expectedHeading }
        expectation(for: extended, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(presentation.exists, "the composer stays open while the range grows")
        _ = app.staticTexts["no-such-element"].waitForExistence(timeout: 1.5)
        XCTAssertTrue(presentation.exists, "and stays open after the tap settles")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-live-tap-extended"; shot.lifetime = .keepAlways; add(shot)
    }

    /// A tap held past the scroll view's touch delay on a commented line's code
    /// selects the line, and the gutter mark beside it still shows the comment.
    /// The mark had its own gesture; SwiftUI hit-tests a touch's contact area,
    /// so the mark, a child of the row, won taps on the code 24 pt away (the
    /// first tap on "TWO" failed in 4 of 4 cold runs, deterministically once
    /// the mark was a plain tap gesture).
    func testHeldTapBesideACommentMarkSelectsTheLine() {
        let app = launch("unified")
        defer { app.terminate() }
        let diff = app.descendants(matching: .any)["changeset-diff"]
        let two = diff.staticTexts["TWO"].firstMatch
        XCTAssertTrue(two.waitForExistence(timeout: 10))
        let mark = app.buttons["changeset-comment-mark-fixture-comment"]
        XCTAssertTrue(mark.exists, "the commented line's mark is a button")
        let location = app.staticTexts["changeset-comment-input-location"]
        if UIDevice.current.userInterfaceIdiom == .pad {
            // The comments column already shows, so the mark only scrolls to its card.
            mark.tap()
            XCTAssertFalse(location.waitForExistence(timeout: 2), "the mark shows its comment; it doesn't select the line")
        }
        two.press(forDuration: 0.25)
        XCTAssertTrue(location.waitForExistence(timeout: 5), "a held tap on the code beside the mark selects the line")
        XCTAssertEqual(location.label, lineHeading(2))
    }

    /// "Comment on File" on a change with no lines (a mode change) comments on
    /// the file: the composer names it alone, with no line, quote or range hint
    /// (peer C-04, r3 showed "mode.sh:1–1" quoting the path).
    func testFileCommentNamesTheFileWithoutALine() {
        let app = launch("mode")
        defer { app.terminate() }
        let comment = app.buttons["Comment on File"].firstMatch
        XCTAssertTrue(comment.waitForExistence(timeout: 10))
        comment.tap()
        let location = app.staticTexts["changeset-comment-input-location"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertEqual(location.label, "mode.sh")
        XCTAssertFalse(app.staticTexts["Tap another line to extend the range"].exists)
        let quote = app.staticTexts["changeset-comment-input-quote"]
        XCTAssertTrue(!quote.exists || quote.label.isEmpty, "no quote: \(quote.label)")
    }

    func testMultilineComposerActionsStayAboveSoftwareKeyboardInUnifiedAndSplit() {
        for ignoresKeyboard in [false, true] {
            for scene in ["composer", "split-composer"] {
                let app = launch(scene, keyboard: true, ignoresKeyboard: ignoresKeyboard)
                defer { app.terminate() }
                let input = app.textFields["changeset-comment-input"]
                XCTAssertTrue(input.waitForExistence(timeout: 10))
                let presentation = composerPresentation(app)
                XCTAssertTrue(presentation.exists, "regular review uses an inline card; compact review uses a sheet")
                XCTAssertEqual(app.buttons.matching(identifier: "changeset-comment-input-add").count, 1)
                XCTAssertEqual(app.buttons.matching(identifier: "changeset-comment-input-cancel").count, 1)
                input.tap()
                let keyboard = app.keyboards.firstMatch
                XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "enable the simulator software keyboard")
                input.typeText("\nsecond line\nthird line")
                let addComment = app.buttons["changeset-comment-input-add"]
                XCTAssertTrue(addComment.waitForExistence(timeout: 5))
                let aboveKeyboard = NSPredicate { _, _ in
                    addComment.isHittable && addComment.frame.maxY <= keyboard.frame.minY
                }
                expectation(for: aboveKeyboard, evaluatedWith: nil)
                waitForExpectations(timeout: 5)
                XCTAssertTrue(addComment.isHittable)
                XCTAssertLessThanOrEqual(addComment.frame.maxY, keyboard.frame.minY)
                let capture = XCTAttachment(screenshot: app.screenshot())
                capture.name = "changeset-keyboard-" + scene + (ignoresKeyboard ? "-embedded" : "")
                capture.lifetime = .keepAlways
                add(capture)
                addComment.tap()
                let send = toolbarSend(app)
                XCTAssertTrue(send.waitForExistence(timeout: 5))
                XCTAssertTrue(send.isEnabled)
            }
        }
    }


    func testLargestTextComposerActionsAndQuoteSurviveSoftwareKeyboardInUnifiedAndSplit() {
        for ignoresKeyboard in [false, true] {
            for scene in ["composer", "split-composer"] {
                let app = launch(scene, keyboard: true, ignoresKeyboard: ignoresKeyboard, largestText: true)
                defer { app.terminate() }
                let input = app.textFields["changeset-comment-input"]
                XCTAssertTrue(input.waitForExistence(timeout: 10))
                let presentation = composerPresentation(app)
                XCTAssertTrue(presentation.exists, "regular review uses an inline card; compact review uses a sheet")
                XCTAssertEqual(app.buttons.matching(identifier: "changeset-comment-input-add").count, 1)
                XCTAssertEqual(app.buttons.matching(identifier: "changeset-comment-input-cancel").count, 1)
                input.tap()
                let keyboard = app.keyboards.firstMatch
                XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "enable the simulator software keyboard")
                input.typeText("\nsecond line\nthird line")
                let cancel = app.buttons["changeset-comment-input-cancel"]
                let addComment = app.buttons["changeset-comment-input-add"]
                let visible = NSPredicate { _, _ in
                    cancel.isHittable && addComment.isHittable &&
                        cancel.frame.maxY <= keyboard.frame.minY && addComment.frame.maxY <= keyboard.frame.minY
                }
                expectation(for: visible, evaluatedWith: nil)
                waitForExpectations(timeout: 5)
                for button in [cancel, addComment] {
                    XCTAssertTrue(button.isHittable)
                    XCTAssertLessThanOrEqual(button.frame.maxY, keyboard.frame.minY)
                    XCTAssertGreaterThanOrEqual(button.frame.height, 44)
                    XCTAssertGreaterThanOrEqual(button.frame.width, 44)
                }
                let quote = app.staticTexts["changeset-comment-input-quote"]
                XCTAssertTrue(quote.exists, "the anchor quote remains in the scrollable composer")
                XCTAssertGreaterThanOrEqual(input.frame.height, 30, "the editor retains a complete line at AX5")
                let editor = app.descendants(matching: .any).matching(identifier: "changeset-comment-input-editor").firstMatch
                XCTAssertGreaterThanOrEqual(editor.frame.height, input.frame.height)
                // The quote scrolls in its own viewport above the field, never under it,
                // and keeps at least one line.
                let context = app.descendants(matching: .any).matching(identifier: "changeset-comment-input-context").firstMatch
                XCTAssertLessThanOrEqual(context.frame.maxY, input.frame.minY + 0.5, "quote viewport \(context.frame) runs under the field \(input.frame)")
                XCTAssertGreaterThanOrEqual(context.frame.height, 12, "a line of the quote stays visible")
                revealQuote(quote, in: context)
                XCTAssertTrue(quote.isHittable, "scrolling the composer reveals the quote")
                XCTAssertTrue(keyboard.exists)
                let capture = XCTAttachment(screenshot: app.screenshot())
                capture.name = "changeset-keyboard-ax5-" + scene + (ignoresKeyboard ? "-embedded" : "")
                capture.lifetime = .keepAlways
                add(capture)
                addComment.tap()
                let send = toolbarSend(app)
                XCTAssertTrue(send.waitForExistence(timeout: 5))
                XCTAssertTrue(send.isEnabled)
            }
        }
    }

    // Every canned state, in three tests of about two minutes each: one test
    // of all 31 launches took six minutes and ran past the 7-minute allowance
    // on a loaded host.
    func testReviewCannedStatesHaveVisibleContent() {
        cannedStatesHaveVisibleContent(["unified", "split", "full", "gap", "gap-comment", "entry-points", "phone-list", "phone-file",
                                        "composer", "removed-comment", "outdated", "send"])
    }

    func testTreeCannedStatesHaveVisibleContent() {
        cannedStatesHaveVisibleContent(["clean", "compare", "nested", "removed-tree", "binary", "rename", "delete", "mode", "submodule", "crlf"])
    }

    func testLimitAndFailureCannedStatesHaveVisibleContent() {
        cannedStatesHaveVisibleContent(["large", "capped", "oversized", "no-agent", "agent-off", "failed", "lockfile", "live", "detached"])
    }

    private func cannedStatesHaveVisibleContent(_ scenes: [String]) {
        for scene in scenes {
            let app = launch(scene)
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "changeset-" + scene
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertFalse(app.staticTexts["Loading artifact"].exists)
            app.terminate()
        }
    }

    /// Every integer in a label, ignoring digit grouping ("10,014 of 11,248 files").
    private func numbers(_ label: String) -> [Int] {
        label.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\u{202F}", with: "")
            .split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    func testLargeChangeSetsListEveryFileAndCountWhatIsNotShown() {
        for (scene, generated) in [("list-600", 600), ("list-5000", 5_000), ("list-capped", 10_000)] {
            let app = launch(scene)
            defer { app.terminate() }
            let count = app.staticTexts["changeset-files-count"]
            XCTAssertTrue(count.waitForExistence(timeout: 20), scene)
            let values = numbers(count.label)
            XCTAssertGreaterThanOrEqual(values.first ?? 0, generated, "\(scene): \(count.label)")
            let firstFile = app.buttons["changeset-file-generated/module-00001.swift"]
            XCTAssertTrue(firstFile.waitForExistence(timeout: 10), scene)
            if wide && scene == "list-600" {
                let folder = app.buttons["changeset-tree-generated"]
                XCTAssertTrue(folder.waitForExistence(timeout: 5))
                folder.tap()
                XCTAssertTrue(firstFile.waitForNonExistence(timeout: 5))
                folder.tap()
                XCTAssertTrue(firstFile.waitForExistence(timeout: 5))
            }
            XCTAssertFalse(app.staticTexts["This read is incomplete; retry to see the rest"].exists, scene)
            if scene == "list-capped" {
                // The listed count, then the whole tree's ("N of M files").
                XCTAssertEqual(values.count, 2, count.label)
                XCTAssertEqual((values.last ?? 0) - (values.first ?? 0), 1_234, count.label)
            } else {
                XCTAssertEqual(values.count, 1, count.label)
            }
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-" + scene; shot.lifetime = .keepAlways; add(shot)
        }
    }

    /// A phone's list comes back on the file the user was reading, even past
    /// 600 rows of estimated lazy heights.
    func testPhoneListReturnsToTheSelectedFileInALargeSet() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "the iPad list is a sidebar")
        let app = launch("list-600-selected")
        defer { app.terminate() }
        let selected = app.buttons["changeset-file-plain.txt"]
        XCTAssertTrue(selected.waitForExistence(timeout: 20))
        let landed = NSPredicate { _, _ in
            selected.isHittable && app.windows.firstMatch.frame.contains(CGPoint(x: selected.frame.midX, y: selected.frame.midY))
        }
        expectation(for: landed, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-list-600-selected"; shot.lifetime = .keepAlways; add(shot)
    }

    func testRefusedSendSaysWhyAndWhereTheReviewWasSaved() {
        let app = launch("send-refused")
        defer { app.terminate() }
        let send = app.buttons["changeset-send-confirm"]
        XCTAssertTrue(send.waitForExistence(timeout: 15))
        send.tap()
        let error = app.descendants(matching: .any).matching(identifier: "changeset-send-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.contains("already has unsent text"), error.label)
        // A refusal that wrote nothing to the terminal clears the pending
        // delivery, so the next Send writes a fresh file: the error says why,
        // and the sheet stays open to try again. (This asserted the saved path
        // in the error from the start; the error never carried it.)
        XCTAssertTrue(send.exists && send.isEnabled, "the sheet stays open for another try")
        XCTAssertFalse(app.staticTexts["The agent did not confirm this review; check its queue before retrying"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-send-refused"; shot.lifetime = .keepAlways; add(shot)
    }

    /// Peer S-09 (r6): Send pressed in the open sheet while a read ran did
    /// nothing. It now shows the spinner, waits for the read, and sends once.
    /// The harness holds its read for 8 s from launch; if the tap lands after
    /// it, the send is immediate and the waiting checks fail rather than pass.
    func testSheetSendDuringAReadWaitsForItThenSends() {
        let app = launch("send-while-reading")
        defer { app.terminate() }
        let send = app.buttons["changeset-send-confirm"]
        XCTAssertTrue(send.waitForExistence(timeout: 15))
        XCTAssertTrue(send.isEnabled, "Send stays enabled through a background read")
        send.tap()
        let sent = app.staticTexts["Review handed to the agent send queue"]
        XCTAssertFalse(sent.waitForExistence(timeout: 1), "the press waits for the read")
        XCTAssertTrue(send.exists, "the sheet stays open while it waits")
        XCTAssertFalse(send.isEnabled, "and shows the spinner in place of Send")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-send-waiting"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(sent.waitForExistence(timeout: 15), "the review goes once the read finishes")
        XCTAssertTrue(send.waitForNonExistence(timeout: 5), "and the sheet closes")
        XCTAssertFalse(app.descendants(matching: .any)["changeset-send-error"].exists)
    }

    func testLiveFixtureActuallyPublishesASameSizeEdit() {
        let app = launch("live")
        XCTAssertTrue(app.staticTexts["Two"].waitForExistence(timeout: 10))
        app.terminate()
    }

    func testNoRepositoryHasNoEntryPoint() {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_CHANGESET_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_CHANGESET_SCENE"] = "no-repository"
        app.launch()
        XCTAssertTrue(app.staticTexts["/fixture/notes"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["changeset-folder-entry"].exists)
        app.terminate()
    }

    /// Positive control for the absence check above: the same query finds the
    /// entry when a repository is known, so the absence is not vacuous.
    func testRepositoryShowsEntryPoint() {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_CHANGESET_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_CHANGESET_SCENE"] = "entry-points"
        app.launch()
        XCTAssertTrue(app.buttons["changeset-folder-entry"].firstMatch.waitForExistence(timeout: 10))
        let thread = app.buttons["agent-center-v2-changes"]
        XCTAssertTrue(thread.waitForExistence(timeout: 10))
        XCTAssertEqual(thread.value as? String, "0")
        XCTAssertTrue(app.staticTexts["repo · feature · ± 0"].exists)
        app.terminate()
    }

    func testDirtyTreeMenuComparisonAndSwappedFiles() {
        let app = launch("phone-list")
        defer { app.terminate() }
        let source = app.buttons["changeset-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(source.label, "Showing: Main checkout · feature — Uncommitted changes")
        app.buttons["changeset-file-plain.txt"].tap()
        XCTAssertEqual(source.label, "Showing: Main checkout · feature — Uncommitted changes")
        source.tap()
        app.buttons["changeset-source-compare"].tap()
        app.buttons["changeset-branch-refs/heads/main"].tap()
        let header = app.descendants(matching: .any)["changeset-comparison-header"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertEqual(source.label, "Showing: main ← feature — 3 commits")
        XCTAssertTrue(app.buttons["changeset-file-plain.txt"].exists)
        source.tap()
        app.buttons["changeset-swap"].tap()
        XCTAssertEqual(source.label, "Showing: feature ← main — 2 commits")
        XCTAssertTrue(app.buttons["changeset-file-crlf.txt"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["changeset-file-plain.txt"].exists)
        source.tap()
        app.buttons["changeset-working-copy"].tap()
        XCTAssertEqual(source.label, "Showing: Main checkout · feature — Uncommitted changes")
        source.tap()
        app.buttons["linked · aux"].tap()
        XCTAssertTrue(app.staticTexts["Working tree is clean"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(source.label.hasPrefix("Showing: linked · "))
    }

    /// The checked-out branch is behind main: main...feature is empty. The
    /// empty state says which side has nothing (not "no changes between these
    /// branches") and its button reads the swapped direction, where main's
    /// commits are.
    func testEmptyComparisonNamesItsDirectionAndSwapsToTheOtherSide() {
        let app = launch("behind")
        defer { app.terminate() }
        let source = app.buttons["changeset-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()
        app.buttons["changeset-compare-default"].tap()
        XCTAssertEqual(source.label, "Showing: main ← feature — 0 commits")
        // A regular width shows the empty state in the file list and the diff pane.
        let empty = app.staticTexts.matching(identifier: "changeset-comparison-empty").firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertEqual(empty.label.replacingOccurrences(of: "\u{2019}", with: "'"), "feature has no changes that aren't on main")
        XCTAssertFalse(app.buttons["changeset-file-plain.txt"].exists)
        let swap = app.buttons.matching(identifier: "changeset-empty-swap").firstMatch
        XCTAssertTrue(swap.exists)
        XCTAssertEqual(swap.label, "Compare main with feature")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "changeset-comparison-empty"; shot.lifetime = .keepAlways; add(shot)
        swap.tap()
        XCTAssertEqual(source.label, "Showing: feature ← main — 2 commits")
        XCTAssertTrue(app.buttons["changeset-file-crlf.txt"].waitForExistence(timeout: 5))
        XCTAssertTrue(empty.waitForNonExistence(timeout: 5))
    }

    func testReadOnlyModeHidesReviewAndCommentControls() {
        let app = launch("agent-off")
        XCTAssertFalse(app.otherElements["changeset-review-bar"].exists)
        XCTAssertFalse(app.textFields["changeset-comment-input"].exists)
        XCTAssertFalse(toolbarSend(app).exists)
        app.terminate()
    }

    func testRevealingRestoredFilePreservesUnfinishedComposer() {
        let app = launch("restored-composer")
        let input = app.textFields["changeset-comment-input"]
        if wide, input.waitForExistence(timeout: 3) {
            app.buttons["changeset-comment-input-close"].tap()
            XCTAssertTrue(input.waitForNonExistence(timeout: 5))
        }
        let file = app.buttons["changeset-file-plain.txt"]
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        file.tap()
        if !input.waitForExistence(timeout: 3) { app.buttons["changeset-comment-input-resume"].tap() }
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, "Keep this change scoped to the first request.")
        app.terminate()
    }

    func testRemovedLineComposerAddsDraftAndCanPreviewIt() {
        let app = launch("removed-comment")
        let input = app.textFields["changeset-comment-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText(" Please preserve the removed behavior.")
        let addComment = app.buttons["Add Comment"]
        XCTAssertTrue(addComment.waitForExistence(timeout: 5))
        addComment.tap()
        let send = toolbarSend(app)
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        send.tap()
        // The send form keeps the file on its pushed Preview page.
        let previewRow = app.buttons["changeset-send-preview"]
        XCTAssertTrue(previewRow.waitForExistence(timeout: 5))
        for _ in 0..<8 where !previewRow.isHittable { app.swipeUp() }
        previewRow.tap()
        let preview = app.staticTexts["changeset-send-json"]
        expectation(for: NSPredicate(format: "label CONTAINS %@", "preserve the removed behavior"), evaluatedWith: preview)
        waitForExpectations(timeout: 5)
        app.terminate()
    }

    /// Scrolls the composer's quote viewport until at least a line of the quote
    /// shows inside it. A quote laid out outside the viewport can still be
    /// "hittable" through its visible sliver, so check the overlap itself.
    /// The broken layout centred an overflowing quote box in its viewport: its
    /// first line sat above the viewport, its end below, and it could not scroll.
    /// At rest the content starts at the viewport's top; swiping brings the
    /// quote's end inside it. Call before anything scrolls the viewport.
    private func revealQuote(_ quote: XCUIElement, in context: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let first = context.staticTexts.firstMatch
        XCTAssertTrue(first.exists, "the quote viewport \(context.frame) holds no text", file: file, line: line)
        XCTAssertGreaterThanOrEqual(first.frame.minY, context.frame.minY - 0.5,
            "at rest the viewport's first line \(first.frame) starts above the viewport \(context.frame)", file: file, line: line)
        func shown() -> CGFloat { min(quote.frame.maxY, context.frame.maxY) - max(quote.frame.minY, context.frame.minY) }
        // All of the quote, or a viewport full of it, within a drag's slop: gate35
        // stopped with 14 pt of a 74 pt quote showing, and that sliver had no hit
        // point. gate36's iPhone showed 67 of 74 pt and asked for 10 pt drags,
        // which a scroll view's pan slop swallows whole.
        let slop: CGFloat = 12
        func reached() -> Bool { shown() >= min(quote.frame.height, context.frame.height) - slop }
        // Short held drags sized to what is left (positive moves the text down):
        // at AX5 the line hint below the quote is taller than the viewport, so a
        // fixed swipe can carry the quote past its top.
        func remaining() -> CGFloat {
            let quoteFrame = quote.frame, viewport = context.frame
            if quoteFrame.height >= viewport.height - 1 {
                return quoteFrame.minY > viewport.minY ? viewport.minY - quoteFrame.minY : max(0, viewport.maxY - quoteFrame.maxY)
            }
            let slack = min(4, (viewport.height - quoteFrame.height) / 2)
            if quoteFrame.minY < viewport.minY { return viewport.minY - quoteFrame.minY + slack }
            if quoteFrame.maxY > viewport.maxY { return viewport.maxY - quoteFrame.maxY - slack }
            return 0
        }
        var swipes = 0
        // Where the quote's top sat after each drag (and what was asked), for a failure.
        var trail = ["rest \(Int(quote.frame.minY))"]
        while !reached(), swipes < 10 {
            // The first ~10 pt of a drag only starts the pan, so ask for that much more.
            let wanted = remaining()
            let distance = max(-context.frame.height * 0.7, min(context.frame.height * 0.7, wanted + (wanted < 0 ? -10 : 10)))
            let center = context.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            center.withOffset(CGVector(dx: 0, dy: -distance / 2))
                .press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: distance / 2)), withVelocity: .slow, thenHoldForDuration: 0.3)
            swipes += 1
            trail.append("\(Int(distance))→\(Int(quote.frame.minY))")
        }
        XCTAssertTrue(reached(), "the quote's end \(quote.frame) stays outside its viewport \(context.frame) after \(swipes) drag(s): \(trail.joined(separator: ", "))",
                      file: file, line: line)
    }

    /// Lowers a phone's composer sheet to half height by its grabber and checks
    /// that it went: the keyboard is put away. Under load a synthesized drag
    /// can arrive compressed (0.12 s for 262 pt) and the sheet springs back
    /// with the keyboard up; gate34 saw that in 2 of 29 tests in one class run,
    /// and both passed 3 of 3 alone. A person drags again, so one slower drag
    /// follows before the assertion.
    private func lowerPhoneComposer(_ presentation: XCUIElement, in app: XCUIApplication) {
        for velocity: XCUIGestureVelocity in [.default, 300] {
            let top = presentation.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01))
            top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: app.frame.height * 0.3)),
                      withVelocity: velocity, thenHoldForDuration: 0.1)
            if app.keyboards.firstMatch.waitForNonExistence(timeout: 5) { break }
        }
        waitUntilAtRest(presentation, in: app)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "lowering the sheet puts the keyboard away: \(presentation.frame)")
        XCTAssertTrue(presentation.exists, "lowered, not dismissed")
    }

    /// A phone's sheet runs from its top edge to the bottom of the screen, and
    /// its element's frame is only its content: a line is clear when it sits
    /// above that top. An iPad card occupies its own row.
    private func isClear(_ line: CGRect, of presentation: XCUIElement) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone ? line.maxY < presentation.frame.minY - 16 : !presentation.frame.intersects(line)
    }

    // MARK: Long lines (peer D-10, r5 iPad SSH unicode-long)

    /// The topmost loaded copy of the 22,000-character line: the deleted one
    /// comes first. (Wrapped, the deleted copy is ~7,700 pt tall on a phone,
    /// so the lazy stack never loads the added copy below it; gate34 looked
    /// for the added copy's changed segment and found nothing.)
    private func longLine(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "segment-00001 segment-00002")).firstMatch
    }

    private func toggleWrap(in app: XCUIApplication) {
        let options = app.buttons[wide ? "changeset-view-options" : "changeset-file-options"]
        XCTAssertTrue(options.waitForExistence(timeout: 3))
        options.tap()
        let identified = app.descendants(matching: .any)["changeset-wrap"].firstMatch
        let item = identified.exists ? identified : app.buttons["Wrap Lines"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 3), "no Wrap Lines menu item")
        item.tap()
    }

    /// Drags left over the visible start of `line` and returns how far its text moved.
    private func dragSideways(_ line: XCUIElement, in app: XCUIApplication, name: String) -> (distance: CGFloat, moved: CGFloat) {
        let window = app.windows.firstMatch.frame
        let start = line.frame
        let left = max(start.minX, window.minX) + 8
        let span = (window.maxX - left) * 0.5
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: left + span * 0.9, dy: start.minY + 10))
        let to = origin.withOffset(CGVector(dx: left + span * 0.1, dy: start.minY + 10))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 500, thenHoldForDuration: 0.2)
        waitUntilAtRest(line, in: app, timeout: 3)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        return (span * 0.8, start.minX - line.frame.minX)
    }

    /// The share of a deletion's red fill among the untinted pixels along
    /// `line`'s row, across the right half of the visible diff. Glyphs are
    /// grey and count as untinted, so a filled row reads well above 0.3 and a
    /// row with no fill reads near 0. Nil when the screenshot can't be mapped.
    private func deletionFillShare(of line: XCUIElement, in app: XCUIApplication, name: String) -> Double? {
        guard let viewport = diffViewport(app),
              let pixels = rowPixels(of: line, from: viewport.midX, to: viewport.maxX - 4, in: app, name: name) else { return nil }
        var tinted = 0, plain = 0
        for (r, g, b) in pixels {
            if r - g >= 6 && r - b >= 6 { tinted += 1 } else if max(r, g, b) - min(r, g, b) <= 4 { plain += 1 }
        }
        return tinted + plain == 0 ? nil : Double(tinted) / Double(tinted + plain)
    }

    /// The diff's scroll view: the narrowest one holding the long line.
    private func diffViewport(_ app: XCUIApplication) -> CGRect? {
        let longest = NSPredicate(format: "label BEGINSWITH %@", "segment-00001 segment-00002")
        return app.scrollViews.containing(longest).allElementsBoundByIndex.map(\.frame).filter { $0.width > 100 }
            .min(by: { $0.width < $1.width })
    }

    /// The screen's pixels along `line`'s row between two x positions
    /// (points). The capture is drawn upright at the app's size first: a
    /// landscape iPad's raw capture is rotated, so gate35 sampled the wrong
    /// band and read 0% fill. The attachment, under `name`, is the image that
    /// was sampled with the band outlined. Nil when the shot can't be mapped.
    private func rowPixels(of line: XCUIElement, from minX: CGFloat, to maxX: CGFloat, in app: XCUIApplication,
                           name: String) -> [(Int, Int, Int)]? {
        let captured = XCUIScreen.main.screenshot().image
        let size = app.frame.size
        guard size.width > 0, size.height > 0, maxX > minX, captured.size.height > 0,
              abs(captured.size.width / captured.size.height - size.width / size.height) < 0.02 else {
            let shot = XCTAttachment(image: captured)
            shot.name = name + "-unmapped"; shot.lifetime = .keepAlways; add(shot)
            return nil
        }
        let scale = captured.size.width * captured.scale / size.width
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let pixelSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let upright = UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            captured.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
        let row = line.frame
        let band = CGRect(x: (minX - app.frame.minX) * scale, y: (row.minY + 2 - app.frame.minY) * scale,
                          width: (maxX - minX) * scale, height: max(1, row.height - 4) * scale)
            .integral.intersection(CGRect(origin: .zero, size: pixelSize))
        let outlined = UIGraphicsImageRenderer(size: pixelSize, format: format).image { context in
            upright.draw(at: .zero)
            UIColor.magenta.setStroke(); context.stroke(band.insetBy(dx: -2, dy: -2))
        }
        let shot = XCTAttachment(image: outlined)
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        guard !band.isEmpty, let image = upright.cgImage, let crop = image.cropping(to: band) else { return nil }
        let width = crop.width, height = crop.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 0, to: bytes.count, by: 4).map { (Int(bytes[$0]), Int(bytes[$0 + 1]), Int(bytes[$0 + 2])) }
    }

    /// The share of glyph pixels along `line`'s row across the visible diff:
    /// pixels well away from the row's own background (its median), in light
    /// or dark appearance. A drawn line of code reads several percent; a
    /// blank row reads near 0.
    private func glyphInk(of line: XCUIElement, in app: XCUIApplication, name: String) -> Double? {
        guard let viewport = diffViewport(app),
              let pixels = rowPixels(of: line, from: viewport.minX + 8, to: viewport.maxX - 8, in: app, name: name), !pixels.isEmpty
        else { return nil }
        let luma = pixels.map { ($0.0 * 299 + $0.1 * 587 + $0.2 * 114) / 1000 }
        let background = luma.sorted()[luma.count / 2]
        return Double(luma.filter { abs($0 - background) > 60 }.count) / Double(luma.count)
    }

    func testLongUnwrappedLineScrollsSidewaysAndStaysThere() throws {
        // Live r5: the swipe moved the text, rebounded within 0.5 s and settled
        // at the left edge again, so the unwrapped line could not be read.
        let app = launch("long-line", wrap: false)
        defer { app.terminate() }
        let line = longLine(app)
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(line.frame.width, window.width * 4, "the unwrapped line is laid out at full width: \(line.frame)")
        // The fill check's own signature first: at rest, the deleted row's
        // fill covers the viewport in every layout.
        let resting = deletionFillShare(of: line, in: app, name: "long-line-fill-at-rest")
        XCTAssertGreaterThan(resting ?? 0, 0.3, "the deleted row reads as filled before any scroll (share \(String(describing: resting)))")
        let first = dragSideways(line, in: app, name: "long-line-wrap-off-after-drag")
        XCTAssertGreaterThan(first.moved, first.distance * 0.5, "a sideways drag keeps the line where it was dragged (dragged \(first.distance), moved \(first.moved))")
        // Peer D-10 r6: rows were the viewport's width, so past the first
        // screen the long line's fill stopped and the rest was white.
        let scrolled = deletionFillShare(of: line, in: app, name: "long-line-fill-after-drag")
        XCTAssertGreaterThan(scrolled ?? 0, 0.3, "the deleted row stays filled after scrolling sideways (share \(String(describing: scrolled)), at rest \(String(describing: resting)))")
        // Turning wrap on and off again keeps sideways scrolling.
        toggleWrap(in: app)
        XCTAssertTrue(line.waitForExistence(timeout: 3))
        toggleWrap(in: app)
        waitUntilAtRest(line, in: app, timeout: 3)
        let again = dragSideways(line, in: app, name: "long-line-wrap-off-again-after-drag")
        XCTAssertGreaterThan(again.moved, again.distance * 0.5, "after wrap on and off, a sideways drag still scrolls (dragged \(again.distance), moved \(again.moved))")
    }

    func testFastSidewaysFlicksKeepTheLongLineDrawn() throws {
        // Live r6: repeated fast flicks along the 22,000-character line left
        // the code area blank for 9 s; the glyphs came back 2 s after the last
        // movement. A shot right after each flick catches the line mid-glide.
        let app = launch("long-line", wrap: false)
        defer { app.terminate() }
        let line = longLine(app)
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        let viewport = try XCTUnwrap(diffViewport(app), "no diff scroll view")
        let resting = glyphInk(of: line, in: app, name: "long-line-ink-at-rest") ?? 0
        XCTAssertGreaterThan(resting, 0.02, "the resting line reads as drawn (ink \(resting))")
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let y = line.frame.minY + line.frame.height / 2
        var faint: [String] = []
        for flick in 1...6 {
            origin.withOffset(CGVector(dx: viewport.maxX - 24, dy: y))
                .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: viewport.minX + viewport.width * 0.3, dy: y)),
                       withVelocity: 3000, thenHoldForDuration: 0)
            let ink = glyphInk(of: line, in: app, name: "long-line-ink-flick-\(flick)") ?? 0
            if ink < resting * 0.3 { faint.append("flick \(flick): \(ink)") }
        }
        waitUntilAtRest(line, in: app, timeout: 5)
        let settled = glyphInk(of: line, in: app, name: "long-line-ink-settled") ?? 0
        XCTAssertGreaterThan(line.frame.minX, -line.frame.width, "still on the line: \(line.frame)")
        XCTAssertTrue(faint.isEmpty, "the line stays drawn through fast sideways flicks (at rest \(resting), settled \(settled)): \(faint)")
    }

    func testTurningWrapOffDeepInALongLineKeepsTheLineOnScreen() throws {
        // Live r5: Wrap Off with the reader deep inside the wrapped line left the
        // diff blank until Next Change.
        let app = launch("long-line", wrap: true)
        defer { app.terminate() }
        let line = longLine(app)
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        // Deep means the line starts half a screen above the window and still
        // reaches its upper third. Drags aim between those bounds: four fixed
        // drags carried the iPad's shorter wrapped line to 212 pt (gate35).
        func deep() -> Bool {
            line.frame.minY < window.minY - window.height * 0.55 && line.frame.maxY > window.minY + window.height * 0.35
        }
        for _ in 0..<8 where !deep() {
            let target = ((window.minY + window.height * 0.3 - line.frame.height) + (window.minY - window.height * 0.5)) / 2
            let step = max(-window.height * 0.45, min(window.height * 0.45, line.frame.minY - target))
            let start = window.minY + window.height * (step > 0 ? 0.7 : 0.25)
            origin.withOffset(CGVector(dx: window.midX, dy: start))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: window.midX, dy: start - step)), withVelocity: 1200, thenHoldForDuration: 0.1)
            waitUntilAtRest(line, in: app, timeout: 3)
        }
        XCTAssertLessThan(line.frame.minY, window.minY - window.height * 0.5, "the reader is deep inside the wrapped line: \(line.frame)")
        XCTAssertGreaterThan(line.frame.maxY, window.minY + window.height * 0.3, "and still on it: \(line.frame)")
        toggleWrap(in: app)
        waitUntilAtRest(line, in: app, timeout: 3)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "long-line-wrap-off-from-deep"; shot.lifetime = .keepAlways; add(shot)
        let visible = window.insetBy(dx: 0, dy: window.height * 0.1)
        XCTAssertTrue(line.frame.intersects(visible) || app.staticTexts["short line 2"].frame.intersects(visible),
                      "after Wrap Off the diff shows its rows, not a blank region: line \(line.frame), window \(window)")
    }
}

/// Kept apart from `ChangesetReviewProbe`: `typeKey` sends host key events,
/// which switch the simulator to a hardware keyboard for the rest of its
/// session, and the software-keyboard probes that run after it then find no
/// keyboard. Lanes run this class last.
final class ChangesetReviewHardwareKeyProbe: XCTestCase {
    /// j/k move between changes on opening, after the composer is
    /// cancelled, and after ⌘T's address field is cancelled: the review takes
    /// the keyboard back each time, without Tab or a touch.
    func testHardwareKeysMoveBetweenChangesBeforeAndAfterTheComposer() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("hardware-key review navigation is an iPad case") }
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["TESSERA_CHANGESET_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_CHANGESET_SCENE"] = "unified"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["artifacts-refresh"].waitForExistence(timeout: 15))
        defer { app.terminate() }
        let counter = app.staticTexts["changeset-change-position"]
        XCTAssertTrue(counter.waitForExistence(timeout: 10))
        XCTAssertEqual(counter.label, "0 / 2")
        func expectCounter(_ label: String, _ message: String) {
            expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: counter)
            waitForExpectations(timeout: 5)
            XCTAssertEqual(counter.label, label, message)
        }
        app.typeKey("j", modifierFlags: [])
        expectCounter("1 / 2", "j moves to the first change")
        app.typeKey("c", modifierFlags: [])
        let cancel = app.buttons["changeset-comment-input-cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "c comments on the current change")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        app.typeKey("j", modifierFlags: [])
        expectCounter("2 / 2", "j still moves after the composer is cancelled")
        app.typeKey("t", modifierFlags: .command)
        let addressCancel = app.buttons["artifacts-address-cancel"]
        XCTAssertTrue(addressCancel.waitForExistence(timeout: 5), "⌘T still reaches the browser while the review holds the keyboard")
        addressCancel.tap()
        XCTAssertTrue(addressCancel.waitForNonExistence(timeout: 5))
        app.typeKey("k", modifierFlags: [])
        expectCounter("1 / 2", "k moves after the address field is cancelled")
    }

    /// Peer H-09: a document composer opened with a hardware keyboard takes the
    /// keys itself. ⌘Return adds the comment; Esc puts the composer away with
    /// its text, as Close does (Continue Comment brings it back; only
    /// Cancel discards). Over an HTML page and a Markdown document, the field isn't touched first: it opens focused.
    func testDocumentComposerEscapePutsItAway() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad hardware-key case") }
        // typeKey doesn't deliver Esc on the iOS 27 simulators. In gate35 every typeKey
        // Esc case failed, and real HID Esc passed the same composer cases:
        // scripts/uitest/run-document-review-escape-keys.sh covers Esc. Set
        // TESSERA_PROBE_TYPEKEY_ESC=1 to try typeKey on a later simulator.
        if ProcessInfo.processInfo.environment["TESSERA_PROBE_TYPEKEY_ESC"] != "1" {
            throw XCTSkip("typeKey Esc isn't delivered here; run-document-review-escape-keys.sh sends real HID Esc")
        }
        func launch(_ kind: String) -> XCUIApplication {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_STATE"] = "composer"
            app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_KIND"] = kind
            XCUIDevice.shared.orientation = .landscapeLeft
            app.launch()
            let input = app.textFields["document-review-comment-input"]
            XCTAssertTrue(input.waitForExistence(timeout: 15), "\(kind): the composer opens")
            let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: input)
            XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed, "\(kind): the composer opens focused")
            XCTAssertTrue(app.buttons["document-review-comment-1"].exists, "\(kind): the fixture's comment")
            return app
        }
        // ⌘Return isn't asserted here: XCUITest typeKey never delivers Return
        // on these simulators, only its modifiers (gate33: the composer stayed
        // open). ⌘↩ is covered with real HID keys: peer C-06 (r2 PASS) and
        // R-06, and scripts/uitest/run-agent-composer-hardware-keys.sh.
        for kind in ["html", "markdown"] {
            let again = launch(kind)
            again.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            XCTAssertTrue(again.textFields["document-review-comment-input"].waitForNonExistence(timeout: 5), "\(kind): Esc closes the composer")
            XCTAssertFalse(again.buttons["document-review-comment-2"].exists, "\(kind): Esc adds nothing")
            let resume = again.buttons["document-review-comment-input-resume"]
            XCTAssertTrue(resume.waitForExistence(timeout: 5), "\(kind): Esc keeps the comment to continue")
            resume.tap()
            XCTAssertEqual(again.textFields["document-review-comment-input"].value as? String, "Decide this before rollout.", "\(kind): its text comes back")
            again.terminate()
        }
    }

    /// Peer H-09 r4: Esc disarms a freshly armed viewfinder, though tapping
    /// the viewfinder button leaves nothing holding the keyboard.
    func testDocumentViewfinderEscapeDisarms() throws { try viewfinderEscape(settle: 0) }

    /// gate33: Esc sent the moment the button read On didn't disarm. The same
    /// press after a second's settle separates a race with the keyboard
    /// shield from a press that never arrives.
    func testDocumentViewfinderEscapeDisarmsAfterASettle() throws { try viewfinderEscape(settle: 1.0) }

    private func viewfinderEscape(settle: TimeInterval) throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad hardware-key case") }
        // typeKey doesn't deliver Esc on the iOS 27 simulators. In gate35 every typeKey
        // Esc case failed, and real HID Esc passed the same composer cases:
        // scripts/uitest/run-document-review-escape-keys.sh covers Esc. Set
        // TESSERA_PROBE_TYPEKEY_ESC=1 to try typeKey on a later simulator.
        if ProcessInfo.processInfo.environment["TESSERA_PROBE_TYPEKEY_ESC"] != "1" {
            throw XCTSkip("typeKey Esc isn't delivered here; run-document-review-escape-keys.sh sends real HID Esc")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_STATE"] = "drafts"
        app.launchEnvironment["TESSERA_DOCUMENT_REVIEW_KIND"] = "html"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["document-review-pin-1"].waitForExistence(timeout: 15))
        let mark = app.buttons["document-review-mark-element"]
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        for round in 1...2 {
            XCTAssertEqual(mark.value as? String, "Off")
            mark.tap()
            XCTAssertEqual(mark.value as? String, "On", "round \(round): armed")
            if settle > 0 { _ = app.staticTexts["no-such-element"].waitForExistence(timeout: settle) }
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Off'"), object: mark)
            XCTAssertEqual(XCTWaiter.wait(for: [off], timeout: 3), .completed, "round \(round): Esc disarms the viewfinder")
        }
    }
}
