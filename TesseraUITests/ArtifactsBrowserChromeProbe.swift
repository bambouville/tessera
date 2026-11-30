import XCTest

/// Acceptance for the artifacts browser's chrome: the address edits its own
/// tab, a new tab is always new, and the browser's ⌘ chords reach it.
///
/// Host-free: `TESSERA_ARTIFACTS_BROWSER_HARNESS` seeds the tabs over an
/// in-memory reader, and the `laptop` scene's localhost:8001 page is served
/// by a fake handler that answers any path with a page naming that path. No
/// session is opened and no host is contacted.
final class ArtifactsBrowserChromeProbe: XCTestCase {

    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "laptop"
    }

    func testCachedOfflineHTMLRendersAPageAndItsInlineScript() {
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "cached-html"
        app.launch()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20))
        XCTAssertTrue(app.webViews.staticTexts["cached page rendered"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.webViews.staticTexts["inline script ran"].waitForExistence(timeout: 10))
        let address = app.buttons["artifacts-address"]
        XCTAssertTrue(address.label.contains("Cached"), address.label)
        XCTAssertFalse(app.staticTexts["Viewing the cached copy"].exists)
        XCTAssertTrue(app.buttons["artifacts-refresh"].exists)
        XCTAssertEqual(app.buttons["artifacts-refresh"].label, "Reload")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "<!doctype html>")).firstMatch.exists)
    }

    func testFloatingTabsShowOneCloseControlAndCanReorder() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("regular-width tab capsules") }
        // A synthesized press-and-drag stays in the capsule's context menu once
        // it presents; a finger drags out of it. This checks the drop itself;
        // the finger gesture is a manual check.
        app.launchEnvironment["TESSERA_TAB_STRIP_NO_MENU"] = "1"
        try launchOnThePage()
        XCTAssertTrue(app.buttons["artifacts-close-laptop-page"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "artifacts-strip-close-")).count, 0)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "artifacts-tab-strip").firstMatch.exists)
        XCTAssertTrue(app.buttons["artifacts-share-link"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "artifacts-refresh").count, 1)
        let selected = app.buttons["artifacts-tab-laptop-page"]
        let strip = app.descendants(matching: .any).matching(identifier: "artifacts-tab-strip").firstMatch.frame
        let tabs = stripTabs().allElementsBoundByIndex.map { ($0, $0.identifier, $0.frame) }
        let frames = XCTAttachment(string: "strip \(strip)\n" + tabs.map { "\($0.1) \($0.2)" }.joined(separator: "\n"))
        frames.name = "tab-strip-frames"; frames.lifetime = .keepAlways; add(frames)
        let selectedFrame = selected.frame
        // Only a tab wholly inside the strip: one scrolled partly out, or a
        // zero-size one, has no activation point, and isHittable fails the
        // test on it rather than answering false.
        let neighborID = try XCTUnwrap(tabs
            .filter { $0.1 != selected.identifier && $0.2.minX < selectedFrame.minX && $0.2.width > 20
                && strip.insetBy(dx: -1, dy: -1).contains($0.2) && $0.0.isHittable }
            .max(by: { $0.2.minX < $1.2.minX })?.1)
        // By identifier: an element bound by index follows whichever tab moves
        // into its slot, so after the move it named the dragged tab itself.
        let neighbor = app.buttons[neighborID]
        // A drop registers only after the drag hovers over its target: move
        // slowly and hold there before lifting, as a finger does.
        selected.press(forDuration: 0.8, thenDragTo: neighbor, withVelocity: .slow, thenHoldForDuration: 0.8)
        let reordered = NSPredicate { _, _ in selected.frame.minX < neighbor.frame.minX }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reordered, object: nil)], timeout: 5), .completed)
        XCTAssertTrue(selected.isSelected, "reordering preserves the current page")
    }

    /// Tapping the address puts the whole address in a field, all of it
    /// selected: typing replaces it rather than appending. Return loads the
    /// new path in the same tab.
    /// A width change must not leave the selected tab scrolled out of the
    /// strip (peer r11b K5: opening the sidebar beside a selected tab near
    /// the strip's end clipped it). Two starting places: where the strip put
    /// the selection, and the tab dragged to the trailing edge by hand.
    func testSelectedTabStaysInTheStripWhenTheSidebarNarrowsTheBrowser() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("the iPad sidebar narrows the browser beside it") }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "many-tabs"
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SIDEBAR"] = "hidden"
        app.launch()
        let strip = app.scrollViews["artifacts-tab-strip"]
        let selected = app.buttons["artifacts-tab-many-12"]
        let last = app.buttons["artifacts-tab-many-13"]
        XCTAssertTrue(selected.waitForExistence(timeout: 20))
        func inStrip() -> Bool {
            let bounds = strip.frame, tab = selected.frame
            return tab.width > 0 && tab.minX >= bounds.minX - 1 && tab.maxX <= bounds.maxX + 1
        }
        func settle(_ timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)],
                           timeout: timeout) == .completed
        }
        func pause(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pause")], timeout: seconds) }
        func record(_ name: String) {
            let frames = XCTAttachment(string: "strip \(strip.frame)\nselected \(selected.frame)\nlast \(last.frame)")
            frames.name = name; frames.lifetime = .keepAlways; add(frames)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name; shot.lifetime = .keepAlways; add(shot)
        }
        XCTAssertTrue(settle { inStrip() }, "the strip shows the selection at launch: \(selected.frame) in \(strip.frame)")
        var failures: [String] = []
        for pass in ["as placed", "at the trailing edge"] {
            if pass == "at the trailing edge" {
                // Drag the strip by under one tab, so the last tab is cut at
                // the trailing edge and the selection sits beside it, as in
                // the peer's run.
                let start = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: selected.frame.width * 0.8, dy: 0)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
                pause(0.5)
                XCTAssertTrue(inStrip(), "the drag kept the selection in the strip: \(selected.frame) in \(strip.frame)")
                XCTAssertGreaterThan(last.frame.maxX, strip.frame.maxX + 20, "the last tab is cut at the trailing edge")
            }
            let wide = strip.frame.width
            record("\(pass) before")
            app.buttons["artifacts-show-sidebar"].tap()
            XCTAssertTrue(settle { strip.frame.width < wide - 100 }, "the sidebar narrows the strip (\(pass))")
            pause(1)
            record("\(pass) after")
            if !inStrip() { failures.append("\(pass): \(selected.frame) outside \(strip.frame)") }
            app.buttons["artifacts-hide-sidebar"].tap()
            XCTAssertTrue(settle { strip.frame.width >= wide - 1 }, "hiding the sidebar restores the width (\(pass))")
            pause(1)
            if !inStrip() { failures.append("\(pass), widened again: \(selected.frame) outside \(strip.frame)") }
        }
        XCTAssertTrue(failures.isEmpty, "the selected tab left the strip: " + failures.joined(separator: "; "))
    }

    func testTheAddressEditsItsOwnTab() throws {
        try launchOnThePage()
        let before = tabCount()
        app.buttons["artifacts-address"].tap()

        let field = addressField()
        XCTAssertTrue(field.waitForExistence(timeout: 10), "tapping the address opened no field")
        XCTAssertEqual(field.value as? String, "localhost:8001/index.html", "the field should hold the tab's whole address")
        // Selected, so the first keystroke replaces it.
        field.typeText("localhost:8001/laptop.html")
        XCTAssertEqual(field.value as? String, "localhost:8001/laptop.html",
                       "typing should replace the selected address, not add to it")
        field.typeText("\n")

        XCTAssertTrue(app.staticTexts["/laptop.html"].waitForExistence(timeout: 20), "the tab never loaded the new path")
        XCTAssertFalse(field.exists, "Return should end editing")
        XCTAssertEqual(tabCount(), before, "editing the address must not open a tab")
        // A phone has no tab strip: the page above is the edited tab.
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(app.buttons["artifacts-tab-laptop-page"].exists, "the edited tab should keep its place")
            XCTAssertTrue(app.buttons["artifacts-tab-laptop-page"].isSelected)
        }
    }

    /// A link inside the page belongs to its current tab and WebKit history.
    func testPageLinksNavigateInPlaceAndBackReturnsToTheFirstPage() throws {
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        try launchOnThePage()
        let before = tabCount()
        let selected = UIDevice.current.userInterfaceIdiom == .pad
            ? app.buttons["artifacts-tab-laptop-page"] : app.buttons["artifacts-close-laptop-page"]
        XCTAssertTrue(selected.exists, "the fixture's tab must be shown before navigating")
        let details = app.webViews.links["view details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        details.tap()
        XCTAssertTrue(app.staticTexts["/next.html"].waitForExistence(timeout: 20))
        XCTAssertEqual(tabCount(), before)
        XCTAssertTrue(selected.exists, "the link must keep the fixture's tab selected")
        if UIDevice.current.userInterfaceIdiom == .pad { XCTAssertTrue(selected.isSelected) }
        XCTAssertEqual(app.buttons.matching(identifier: "artifacts-back").count, 1,
                       "the visible history button must be distinct from the hidden shortcut")
        XCTAssertEqual(app.buttons.matching(identifier: "artifacts-forward").count, 1)
        let back = app.buttons["artifacts-back"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: back)
        XCTAssertEqual(XCTWaiter().wait(for: [enabled], timeout: 10), .completed)
        back.tap()
        XCTAssertTrue(app.staticTexts["/index.html"].waitForExistence(timeout: 20))
        XCTAssertEqual(tabCount(), before)
        XCTAssertTrue(selected.exists, "Back must return within the fixture's tab")
        if UIDevice.current.userInterfaceIdiom == .pad { XCTAssertTrue(selected.isSelected) }
    }

    func testNativeDocumentLinkReplacesTheCurrentTabWithoutFocusingTheOpenDestination() throws {
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "links"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["artifacts-address"].waitForExistence(timeout: 20))
        let before = tabCount()
        let source = UIDevice.current.userInterfaceIdiom == .pad
            ? app.buttons["artifacts-tab-links-guide"] : app.buttons["artifacts-close-links-guide"]
        XCTAssertTrue(source.exists)
        let setup = app.links["setup"].firstMatch
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
        setup.tap()
        XCTAssertTrue(app.staticTexts["Install the dependencies, then start the dev server."].waitForExistence(timeout: 10))
        XCTAssertEqual(tabCount(), before)
        XCTAssertTrue(source.exists, "the document link must keep the source tab's ID")
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(source.isSelected)
            XCTAssertFalse(app.buttons["artifacts-tab-links-setup"].isSelected)
        }
        app.buttons["artifacts-address"].tap()
        XCTAssertTrue(addressField().waitForExistence(timeout: 5))
        XCTAssertEqual(addressField().value as? String, "docs-box:/srv/atlas/docs/setup.md")
        app.buttons["artifacts-address-cancel"].tap()
        XCTAssertTrue(waitForAbsence(of: addressField()))
        XCTAssertTrue(source.exists)
    }

    /// ⌘L opens the same field a tap does, and tapping away puts the
    /// address back and leaves the page as it was. (Esc runs in
    /// `testHardwareKeysReachFocusedFields`: while a field has focus, the
    /// simulator's software keyboard takes `typeKey`'s Esc and ⌘ chords.)
    func testCommandLOpensWhatATapOpensAndTappingAwayRestores() throws {
        try launchOnThePage()
        let address = app.buttons["artifacts-address"]
        let label = address.label
        address.tap()
        let field = addressField()
        XCTAssertTrue(field.waitForExistence(timeout: 10), "tapping the address opened no field")
        let tapped = field.value as? String
        XCTAssertEqual(tapped, "localhost:8001/index.html")
        tapAway()
        XCTAssertTrue(waitForAbsence(of: field), "a tap away should end editing")

        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 10), "⌘L opened no field")
        XCTAssertEqual(field.value as? String, tapped, "⌘L should do what a tap does")
        field.typeText("somewhere-else")
        XCTAssertEqual(field.value as? String, "somewhere-else", "⌘L should select the address, as a tap does")
        tapAway()
        XCTAssertTrue(waitForAbsence(of: field), "a tap away should end editing")
        XCTAssertTrue(app.staticTexts["/index.html"].exists, "a tap away must leave the page where it was")
        XCTAssertEqual(address.label, label, "a tap away should put the address back")
    }

    /// ⌘T, then an address on a port that already has a tab, opens a second
    /// tab beside the first instead of jumping to it.
    func testNewTabOpensBesideAnOpenPort() throws {
        try requireTabStrip()
        try launchOnThePage()
        let before = tabCount()
        app.typeKey("t", modifierFlags: .command)
        let field = addressField()
        XCTAssertTrue(field.waitForExistence(timeout: 10), "⌘T opened no field")
        XCTAssertEqual((field.value as? String).flatMap { $0 == field.placeholderValue ? "" : $0 } ?? "", "",
                       "a new tab starts with an empty field")
        field.typeText("localhost:8001")
        let switchRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Switch to Tab'")).firstMatch
        XCTAssertTrue(switchRow.waitForExistence(timeout: 10),
                      "the open localhost:8001 tab should be offered as a tab to switch to")
        field.typeText("/laptop.html")
        XCTAssertEqual(field.value as? String, "localhost:8001/laptop.html")
        field.typeText("\n")

        XCTAssertTrue(app.staticTexts["/laptop.html"].waitForExistence(timeout: 20), "the new tab never loaded")
        XCTAssertEqual(tabCount(), before + 1, "⌘T should have opened one more tab")
        XCTAssertTrue(app.buttons["artifacts-tab-laptop-page"].exists, "the first localhost:8001 tab should stay open")
        XCTAssertFalse(app.buttons["artifacts-tab-laptop-page"].isSelected, "the new tab should be the selected one")
    }

    /// The compact pushed tab and overview each own their hardware commands.
    func testPhoneCommandTOpensANewTabFromBothNavigationScreens() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("compact navigation regression") }
        try launchOnThePage()
        for overview in [false, true] {
            if overview {
                app.buttons["artifacts-overview-back"].tap()
                XCTAssertTrue(anything("artifacts-overview").waitForExistence(timeout: 10))
            }
            app.typeKey("t", modifierFlags: .command)
            let field = addressField()
            XCTAssertTrue(field.waitForExistence(timeout: 10), "⌘T opened no new-tab field")
            field.typeText("localhost:8001/phone-new-tab.html\n")
            XCTAssertTrue(app.staticTexts["/phone-new-tab.html"].waitForExistence(timeout: 20))
        }
    }

    /// The browser's chords act on the browser while it has the keyboard.
    func testBrowserChordsReachTheBrowser() throws {
        try requireTabStrip()
        try launchOnThePage()
        assertOneNewTabControl("on a page")
        let count = tabCount()

        toggle("\\", [.command, .shift], until: { self.anything("artifacts-overview").exists }, "⌘⇧\\ showed no overview")
        XCTAssertFalse(anything("artifacts-tab-strip").exists, "the strip should hide behind the overview")
        assertOneNewTabControl("on the overview")
        toggle("\\", [.command, .shift], until: { !self.anything("artifacts-overview").exists },
               "⌘⇧\\ again should leave the overview")

        app.typeKey("1", modifierFlags: .command)
        let first = stripTabs().element(boundBy: 0)
        XCTAssertTrue(waitForSelection(of: first), "⌘1 should select the first tab")
        app.typeKey("9", modifierFlags: .command)
        let last = stripTabs().element(boundBy: count - 1)
        XCTAssertTrue(waitForSelection(of: last), "⌘9 should select the last tab")

        app.typeKey("[", modifierFlags: [.command, .shift])
        let previous = stripTabs().element(boundBy: count - 2)
        XCTAssertTrue(waitForSelection(of: previous), "⌘⇧[ should select the previous tab")
        app.typeKey("]", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitForSelection(of: last), "⌘⇧] should select the next tab")

        let closing = last.identifier
        let closingLabel = last.label
        app.typeKey("w", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitForAbsence(of: app.buttons[closing]), "⌘⇧W should close the tab")
        XCTAssertEqual(tabCount(), count - 1)
        app.typeKey("t", modifierFlags: [.command, .shift])
        // A reopened tab is a new tab: a new identity, the same address.
        let reopened = stripTabs().matching(NSPredicate(format: "label == %@", closingLabel)).firstMatch
        XCTAssertTrue(reopened.waitForExistence(timeout: 10), "⌘⇧T should reopen the closed tab")
        XCTAssertTrue(waitForSelection(of: reopened), "the reopened tab should be the selected one")
        XCTAssertEqual(tabCount(), count)
    }

    /// Hardware keys while a field has focus: ⌘⇧\ from the page's own
    /// field reaches the browser, and Esc in the address bar ends editing.
    ///
    /// `typeKey` cannot press them here: with a field focused the
    /// simulator shows its software keyboard, which takes `typeKey`'s Esc and
    /// ⌘ chords as text input. So this runs only beside
    /// `artifacts-browser/tools/keys-probe.sh`, which watches for each
    /// `EXTERNAL-KEYS` line below and presses the keys through AXe as a
    /// hardware keyboard does.
    func testHardwareKeysReachFocusedFields() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_EXTERNAL_KEYS"] == "1" else {
            throw XCTSkip("needs a hardware-keyboard driver beside it; see the doc comment")
        }
        try launchOnThePage()
        let pageField = app.webViews.textFields.firstMatch
        XCTAssertTrue(pageField.waitForExistence(timeout: 20), "the page's field never appeared")
        pageField.tap()
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: pageField)
        XCTAssertEqual(XCTWaiter().wait(for: [focused], timeout: 10), .completed, "the page's field never took focus")
        print("EXTERNAL-KEYS page-field-ready")
        XCTAssertTrue(anything("artifacts-overview").waitForExistence(timeout: 120),
                      "⌘⇧\\ from a focused page field showed no overview")

        let open = app.buttons["artifacts-address"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        let field = addressField()
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the overview's address opened no field")
        // The field takes focus on the turn after it appears; Esc before
        // that would reach nothing.
        let editing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
        XCTAssertEqual(XCTWaiter().wait(for: [editing], timeout: 10), .completed, "the address field never took focus")
        print("EXTERNAL-KEYS address-ready")
        XCTAssertTrue(waitForAbsence(of: field, timeout: 120), "Esc should end editing")
        XCTAssertTrue(anything("artifacts-overview").exists, "Esc should leave the overview where it was")
    }

    func testForwardLifetimeAndOriginMoveIntoTheTabMenu() {
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "forwarded"
        app.launch()
        XCTAssertTrue(app.buttons["artifacts-address"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["forwarded for this tab until it closes"].exists)
        app.buttons["artifacts-tab-menu"].tap()
        // A menu's text rows reach accessibility as disabled buttons or as
        // static text depending on the OS, so match by label alone.
        let labelled = { (label: String) in self.app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }
        let lifetime = labelled("Forwarded for this tab · closes with the tab")
        let found = lifetime.waitForExistence(timeout: 5)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "chrome-042-\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad-landscape" : "iphone-portrait")-04-forwarded-tab-menu-footnote"
        capture.lifetime = .keepAlways; add(capture)
        let rows = { self.app.descendants(matching: .any).allElementsBoundByIndex.compactMap { $0.label.isEmpty ? nil : "\($0.elementType.rawValue):\($0.label)" }.joined(separator: " | ") }
        XCTAssertTrue(found, "no forward lifetime in the tab menu: " + rows())
        XCTAssertTrue(labelled("Opened from terminal link").exists, "no origin in the tab menu: " + rows())
    }

    func testAddressCancelKeepsTheSameTabAndTitlePill() throws {
        try launchOnThePage()
        let count = tabCount(), label = app.buttons["artifacts-address"].label
        app.buttons["artifacts-address"].tap()
        XCTAssertTrue(addressField().waitForExistence(timeout: 5))
        app.buttons["artifacts-address-cancel"].tap()
        XCTAssertTrue(waitForAbsence(of: addressField()))
        XCTAssertEqual(tabCount(), count)
        XCTAssertEqual(app.buttons["artifacts-address"].label, label)
        if UIDevice.current.userInterfaceIdiom == .phone {
            app.buttons["artifacts-address"].tap()
            XCTAssertTrue(addressField().waitForExistence(timeout: 5))
            app.buttons["artifacts-overview-back"].tap()
            XCTAssertTrue(waitForAbsence(of: addressField()))
            XCTAssertEqual(app.buttons["artifacts-address"].label, label)
        }
    }

    // MARK: - Helpers

    /// The tab strip, its + and the ⌘T field exist at regular width; a phone
    /// opens tabs from the tab menu and the overview instead.
    private func requireTabStrip() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("regular-width tab strip") }
    }

    private func launchOnThePage() throws {
        app.launch()
        XCTAssertTrue(app.buttons["artifacts-address"].waitForExistence(timeout: 30), "the browser never showed its address")
        XCTAssertTrue(app.staticTexts["/index.html"].waitForExistence(timeout: 20), "the localhost:8001 page never loaded")
    }

    /// A tap on the page below the suggestions (at most 360 pt under the
    /// toolbar) and above the software keyboard. The keyboard's element
    /// leaves out the shortcuts bar above its keys, about 55 pt.
    private func tapAway() {
        // The software keyboard can still be on its way in after ⌘L.
        let keyboard = app.keyboards.firstMatch
        let y = keyboard.waitForExistence(timeout: 5) ? keyboard.frame.minY - 100 : app.frame.height * 0.8
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: y)).tap()
    }

    private func addressField() -> XCUIElement {
        app.textFields.matching(NSPredicate(format: "identifier IN %@", ["artifacts-address-field", "artifacts-quick-open-input"]))
            .firstMatch
    }

    private func anything(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// The strip's tabs, left to right. Only the strip shows tabs while a
    /// page is on screen; the overview's cards replace it. Scoped to the
    /// strip: the toolbar's `artifacts-tab-menu` shares the prefix.
    private func stripTabs() -> XCUIElementQuery {
        anything("artifacts-tab-strip").buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'artifacts-tab-'"))
    }

    private func tabCount() -> Int { stripTabs().count }

    override func record(_ issue: XCTIssue) {
        if app != nil, app.state == .runningForeground {
            print("ArtifactsBrowserChromeProbe tree at failure:\n\(app.debugDescription)")
        }
        super.record(issue)
    }

    private func assertOneNewTabControl(_ where: String, file: StaticString = #filePath, line: UInt = #line) {
        let controls = app.buttons.matching(NSPredicate(format: "label == 'New Tab' OR identifier == 'artifacts-new-tab'"))
        XCTAssertEqual(controls.allElementsBoundByIndex.filter(\.isHittable).count, 1,
                       "exactly one new-tab control should show \(`where`)", file: file, line: line)
        let overviews = app.buttons.matching(NSPredicate(format: "identifier == 'artifacts-show-overview'"))
        XCTAssertLessThanOrEqual(overviews.allElementsBoundByIndex.filter(\.isHittable).count, 1,
                                 "at most one overview control should show \(`where`)", file: file, line: line)
    }

    /// Presses a toggling chord until `state` holds. On a loaded simulator a
    /// synthesized press can outlast the key-repeat delay and toggle twice
    /// (the app logged two fires 0.87 s apart for one press), so a press that
    /// left the state unchanged is pressed again, at most three times.
    private func toggle(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags, until state: () -> Bool,
                        _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<3 {
            app.typeKey(key, modifierFlags: modifiers)
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if state() { return }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
        }
        XCTFail(message, file: file, line: line)
    }

    private func waitForSelection(of element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists, element.isSelected { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    private func waitForAbsence(of element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .completed
    }
}

/// The production ContentView mounts, backed only by the two DEBUG fixtures.
final class ReadingPlaceShellProbe: XCTestCase {
    private var app: XCUIApplication!
    private var results: [String] = []

    /// Each prompt and reply with prose has a copy glyph on its last line.
    /// The harness's waiting thread holds a prompt, whose glyph shares the
    /// timestamp row, and a reply split around tool activity, whose glyph
    /// sits under its prose alone. A glyph tap confirms and resets.
    func testMessageCopyGlyphsConfirmThenReset() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        if !isPad { app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "prompt" }
        // The checkmark normally stays 1.5 s; on a loaded simulator the tap's
        // own idle wait and the first query outlast that, so hold it longer.
        app.launchEnvironment["TESSERA_COPY_FEEDBACK_MS"] = "8000"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let prompt = app.buttons["agent-message-copy-u1"]
        let reply = app.buttons["agent-message-copy-a1"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 20))
        XCTAssertTrue(reply.exists)
        if !isPad {
            for _ in 0..<3 where !prompt.isHittable || !reply.isHittable {
                app.scrollViews["agent-center-v2-transcript"].swipeDown()
            }
        }
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-message-copy-")).count, 2,
                       "one glyph per message with prose")
        for glyph in [prompt, reply] {
            XCTAssertEqual(glyph.label, "Copy Message")
            XCTAssertEqual(glyph.value as? String ?? "", "", glyph.identifier)
        }
        let promptFrame = prompt.frame
        let promptTime = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", ":")).allElementsBoundByIndex
            .first {
                let frame = $0.frame
                return abs(frame.midY - promptFrame.midY) < 8 && (0...20).contains(frame.minX - promptFrame.midX)
            }
        let time = try XCTUnwrap(promptTime, "the prompt's glyph shares its timestamp row")
        XCTAssertLessThanOrEqual(promptFrame.midX + 6, time.frame.minX, "a prompt's whole glyph sits before its time, inside the bubble's edge")
        let promptProse = app.staticTexts["Investigate the files panel flicker and make a plan."]
        let replyProse = app.staticTexts["I found a context-menu backdrop transition that needs an opaque backstop."]

        // The bubble's padding already protects this short prompt's text.
        // Check the top edge too, since the old frame reached above its footer.
        // iOS 26 reports the glyph's accessibility frame 1.25 pt taller at each
        // end than its 18 pt target; the taps decide where the target really is.
        continueAfterFailure = true
        XCTAssertTrue(promptProse.exists && !promptFrame.insetBy(dx: 0, dy: 1.5).intersects(promptProse.frame)
                          && promptFrame.minY >= time.frame.minY - 1.5,
                      "the prompt's copy frame must clear its prose and start at the footer")
        XCTAssertTrue(replyProse.exists && !reply.frame.intersects(replyProse.frame), "the reply's copy frame must clear its prose")
        // The old centered target covered the bottom edge of this text, even on iPad.
        replyProse.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1))
            .withOffset(CGVector(dx: 13, dy: -1.5)).tap()
        XCTAssertNotEqual(reply.value as? String, "Copied", "tapping prose must not activate Copy")
        continueAfterFailure = false

        for glyph in [prompt, reply] {
            glyph.tap()
            let copied = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Copied"), object: glyph)
            XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 5), .completed, glyph.identifier)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "copied-\(glyph.identifier)"; shot.lifetime = .keepAlways; add(shot)
            let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == nil OR value == %@", ""), object: glyph)
            XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 15), .completed, glyph.identifier)
        }
    }

    func testMessageCopyTargetEdgesLeaveNextRowProseUntouched() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "prompt"
        app.launchEnvironment["TESSERA_COPY_TARGET_EDGE_FIXTURE"] = "1"
        app.launchEnvironment["TESSERA_COPY_FEEDBACK_MS"] = "8000"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let cases = [
            (id: "copy-prompt", timeBeforeGlyph: false, hasTime: true,
             nextID: "copy-timed", nextPrefix: "The plan is set."),
            (id: "copy-timed", timeBeforeGlyph: true, hasTime: true,
             nextID: "copy-untimed", nextPrefix: "This reply has prose only."),
            (id: "copy-untimed", timeBeforeGlyph: false, hasTime: false,
             nextID: "copy-next", nextPrefix: "Here is the next row."),
        ]
        let transcript = app.scrollViews["agent-center-v2-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 20))
        let firstCopy = app.buttons["agent-message-copy-copy-prompt"]
        for _ in 0..<3 where !firstCopy.isHittable { transcript.swipeDown(velocity: .slow) }
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let windowFrame = window.frame
        let times = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", ":"))
        var distances: [String] = []

        for row in cases {
            let copy = app.buttons["agent-message-copy-\(row.id)"]
            let nextCopy = app.buttons["agent-message-copy-\(row.nextID)"]
            let nextProse = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", row.nextPrefix)).firstMatch
            XCTAssertTrue(copy.exists && nextCopy.exists && nextProse.exists, row.id)
            XCTAssertEqual(copy.label, "Copy Message", row.id)
            let copyFrame = copy.frame
            let targetX = copyFrame.midX
            let nextFrame = nextProse.frame
            XCTAssertEqual(copyFrame.width, 44, accuracy: 1, row.id)
            // 1.5 pt: iOS 26's accessibility frame is outset 1.25 pt at each end.
            XCTAssertEqual(copyFrame.maxY, nextFrame.minY, accuracy: 1.5, row.id)
            let footerTop: CGFloat
            let footerBottom: CGFloat
            if row.hasTime {
                let time = try XCTUnwrap(times.allElementsBoundByIndex.first {
                    let frame = $0.frame
                    let distance = row.timeBeforeGlyph ? targetX - frame.maxX : frame.minX - targetX
                    return (4...17).contains(nextFrame.minY - frame.maxY) && (0...20).contains(distance)
                }, row.id)
                footerTop = time.frame.minY
                footerBottom = time.frame.maxY
            } else {
                let prose = app.staticTexts["This reply has prose only."]
                XCTAssertTrue(prose.exists, row.id)
                footerTop = prose.frame.maxY + 7
                footerBottom = footerTop + 12
            }
            let rowGap = nextFrame.minY - footerBottom
            distances.append("\(row.id) to next row: \(rowGap) pt")
            XCTAssertEqual(rowGap, 7, accuracy: 1, row.id)

            func tap(x: CGFloat, y: CGFloat) {
                XCTAssertTrue(transcript.frame.contains(CGPoint(x: x, y: y)), row.id)
                origin.withOffset(CGVector(dx: x - windowFrame.minX, dy: y - windowFrame.minY)).tap()
            }

            // Keep the next-row prose tap aligned with the copy target.
            let nextX = min(max(targetX, nextFrame.minX + 2), nextFrame.maxX - 2)
            XCTAssertLessThan(abs(nextX - targetX), 16, row.id)
            tap(x: nextX, y: nextFrame.minY + 1.5)
            XCTAssertTrue(copy.value as? String != "Copied" && nextCopy.value as? String != "Copied",
                          "next row tap must not copy \(row.id)")

            // Anchor to the glyph row so this still probes the same part of
            // the extension even when the following row moves.
            var hits = [("top", footerTop + 1.5), ("lower half", footerBottom - 1.5),
                        ("lower extension", footerBottom + 4.5)]
            // The existing confirmation probe already taps the prompt and untimed glyphs.
            if row.timeBeforeGlyph { hits.insert(("glyph", (footerTop + footerBottom) / 2), at: 0) }
            for (index, (position, y)) in hits.enumerated() {
                tap(x: targetX, y: y)
                let copied = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Copied"), object: copy)
                XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 5), .completed, "\(row.id) \(position)")
                if index < hits.count - 1 {
                    let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == nil OR value == %@", ""), object: copy)
                    XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 15), .completed, row.id)
                }
            }
        }
        let last = app.staticTexts["Here is the next row."]
        XCTAssertTrue(last.exists)
        let lastFooterBottom = last.frame.maxY + 7 + 12
        let composerGap = transcript.frame.maxY - lastFooterBottom
        distances.append("last copy row to composer: \(composerGap) pt")
        let readings = XCTAttachment(string: distances.joined(separator: "\n"))
        readings.name = "copy-footer-distances"
        readings.lifetime = .keepAlways
        add(readings)
        XCTAssertEqual(composerGap, 24, accuracy: 1,
                       "the two existing sentinel rows and bottom padding sit before the composer")
    }

    func testCopyFootersPreserveToolAndComposerSpacing() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "prompt"
        app.launchEnvironment["TESSERA_COPY_TARGET_EDGE_FIXTURE"] = "spacing"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let transcript = app.scrollViews["agent-center-v2-transcript"]
        let reply = app.staticTexts["Here is the next row."]
        let tool = app.buttons["agent-tool-run-copy-tool#0"]
        let noGlyph = app.staticTexts["Spacing marker."]
        XCTAssertTrue(transcript.waitForExistence(timeout: 20))
        XCTAssertTrue(reply.isHittable && tool.isHittable && noGlyph.isHittable)

        let replyFooterBottom = reply.frame.maxY + 7 + 12
        let replyToTool = tool.frame.minY - replyFooterBottom
        let toolToNoGlyph = noGlyph.frame.minY - tool.frame.maxY
        let noGlyphToComposer = transcript.frame.maxY - noGlyph.frame.maxY
        let readings = XCTAttachment(string: "reply to tool: \(replyToTool) pt\n"
            + "tool to row without copy: \(toolToNoGlyph) pt\nrow without copy to composer: \(noGlyphToComposer) pt")
        readings.name = "transcript-footer-distances"
        readings.lifetime = .keepAlways
        add(readings)
        XCTAssertEqual(replyToTool, 7, accuracy: 1)
        XCTAssertEqual(toolToNoGlyph, 7, accuracy: 1)
        XCTAssertEqual(noGlyphToComposer, 24, accuracy: 1)
    }

    /// RP-01: a reader who pans slowly back to the conversation's first
    /// messages and leaves keeps that place in every section round trip; the
    /// thread must not come back at its newest messages.
    func testThreadReadAtItsFirstMessagesSurvivesSectionSwitches() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_READING_PLACE_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer {
            let attachment = XCTAttachment(string: results.joined(separator: "\n") + "\n")
            attachment.name = "result.txt"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        root("agents")
        let transcript = app.scrollViews["agent-center-v2-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 15))
        let newest = try threadRow()
        // Older pages load as the reader nears them, so pan until the first
        // message itself is on screen rather than a fixed number of times.
        let first = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message 0 ")).firstMatch
        var pans = 0
        while !(first.exists && first.isHittable), pans < 80 {
            transcript.swipeDown(velocity: .slow); pans += 1
        }
        record("thread-first-messages", first.exists && first.isHittable, "pans=\(pans) newest=\(newest)")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        let readingRow = try threadRow()
        let readingY = readingRowText(readingRow)?.frame.minY
        capture("thread-first-messages")
        // A regular iPad's sidebar lists hosts directly and has no hosts section.
        let sections = app.tabBars.firstMatch.exists
            ? ["artifacts", "settings", "hosts", "artifacts"] : ["artifacts", "settings", "artifacts"]
        for section in sections {
            root(section)
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            root("agents")
            XCTAssertTrue(transcript.waitForExistence(timeout: 10))
            let row = try threadRow()
            let backY = readingRowText(readingRow).flatMap { $0.exists ? $0.frame.minY : nil }
            var kept = row == readingRow
            if let readingY, let backY { kept = abs(backY - readingY) < 2 }
            record("thread-first-messages-after-\(section)", kept,
                   "expected=\(readingRow) actual=\(row) rowY=\(readingY.map { "\($0)" } ?? "-")→\(backY.map { "\($0)" } ?? "-")")
            capture("thread-first-messages-after-\(section)")
        }
    }

    func testReadingPlacesAcrossTheRealShell() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_READING_PLACE_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer {
            let attachment = XCTAttachment(string: results.joined(separator: "\n") + "\n")
            attachment.name = "result.txt"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 20))
        // A swipe that lands before the document has laid out scrolls
        // nothing, so swipe until the page has moved, then go deeper.
        var initialPage = 0.0
        for _ in 0..<6 {
            page.swipeUp()
            initialPage = try pageY()
            if initialPage > 200 { break }
        }
        page.swipeUp(); page.swipeUp()
        initialPage = try pageY()
        capture("page-start")
        record("page-start", initialPage > 200, "scrollY=\(initialPage)")

        root("agents")
        let transcript = app.scrollViews["agent-center-v2-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 15))
        let newestRow = try threadRow()
        capture("thread-before")
        transcript.swipeDown(); transcript.swipeDown(); transcript.swipeDown()
        let initialRow = try threadRow()
        record("thread-start", !initialRow.isEmpty && initialRow != "pending" && initialRow != newestRow,
               "before=\(newestRow) older=\(initialRow)")
        capture("thread-start")
        // More and info must not remount or reposition the transcript reader.
        let infoReading = readingRowText(initialRow)
        let infoReadingY = infoReading?.frame.minY
        let more = app.buttons["agent-center-v2-more"]
        XCTAssertTrue(more.exists)
        more.tap()
        capture("thread-more")
        app.buttons["agent-center-v2-info"].tap()
        XCTAssertTrue(app.buttons["agent-center-v2-info-close"].waitForExistence(timeout: 5))
        capture("thread-info")
        app.buttons["agent-center-v2-info-close"].tap()
        let afterInfo = try threadRow()
        let afterInfoY = infoReading.flatMap { $0.exists ? $0.frame.minY : nil }
        var infoKept = afterInfo == initialRow
        if let infoReadingY, let afterInfoY { infoKept = abs(afterInfoY - infoReadingY) < 2 }
        record("thread-info-kept-place", infoKept, "before=\(initialRow) after=\(afterInfo)")
        // Diagnostic: TEST_RUNNER_TESSERA_PLACES_SKIP_TOP_BAR=1 leaves out the band tap.
        let skipTopBar = ProcessInfo.processInfo.environment["TESSERA_PLACES_SKIP_TOP_BAR"] == "1"
        if UIDevice.current.userInterfaceIdiom == .pad, !skipTopBar {
            // Opening and dismissing this menu changes no grouping or thread.
            let grouping = app.buttons["agent-center-v2-group-threads"]
            if grouping.exists {
                XCTAssertTrue(grouping.isHittable, "grouping control is not hittable at the top edge")
                // Tap inside the hidden status bar's band, where the refresh
                // button's centre (window y 26) lost the page's place before
                // the fix; this control's own centre lies below that band.
                let frame = grouping.frame
                let bandY = min(max(26, frame.minY + 2), frame.midY)
                let tapPoint = grouping.coordinate(withNormalizedOffset:
                    CGVector(dx: 0.5, dy: (bandY - frame.minY) / max(frame.height, 1)))
                // The reader's row, by its place on screen: older rows paged
                // in above it change the topmost row without moving it.
                let reading = readingRowText(initialRow)
                let readingY = reading?.frame.minY
                tapPoint.tap()
                let hostOption = app.buttons["Host"]
                XCTAssertTrue(hostOption.waitForExistence(timeout: 5), "top-bar tap did not open the grouping menu")
                // Dismiss below the band: a second band tap is not delivered
                // to the control while its menu is up.
                grouping.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                let dismissed = NSPredicate { _, _ in !hostOption.exists || !hostOption.isHittable }
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dismissed, object: nil)], timeout: 5), .completed)
                // Past the system's ~300 ms scroll-to-top delay and its animation.
                RunLoop.current.run(until: Date().addingTimeInterval(1.5))
                let row = try threadRow()
                let afterY = reading.flatMap { $0.exists ? $0.frame.minY : nil }
                var kept = row == initialRow
                if let readingY, let afterY { kept = abs(afterY - readingY) < 2 }
                record("thread-top-bar", kept,
                       "expected=\(initialRow) actual=\(row) rowY=\(readingY.map { "\($0)" } ?? "-")→\(afterY.map { "\($0)" } ?? "-") tapY=\(bandY) control-frame=\(frame)")
                capture("thread-top-bar")
            } else if app.tabBars.firstMatch.exists {
                // A compact iPad's pushed detail has only actions that change
                // the thread or navigate to a terminal. Keep every other check.
                print("READING_PLACE_NOTE thread-top-bar skipped: compact pushed detail has no side-effect-free top-bar control")
            } else {
                XCTFail("regular iPad is missing its grouping control")
            }
        }

        // The place on screen of the reader's row when they leave. Older rows
        // paged in above it change the topmost row without moving the reader,
        // and a kept sliver of the row above makes that row the topmost one.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let leaveY = readingRowText(initialRow)?.frame.minY
        for pass in 1...2 {
            root("artifacts")
            assertPage("page-return-\(pass)", expected: initialPage)
            root("agents")
            let row = try threadRow()
            let backY = readingRowText(initialRow).flatMap { $0.exists ? $0.frame.minY : nil }
            var kept = row == initialRow
            if let leaveY, let backY { kept = abs(backY - leaveY) < 2 }
            record("thread-return-\(pass)", kept,
                   "expected=\(initialRow) actual=\(row) rowY=\(leaveY.map { "\($0)" } ?? "-")→\(backY.map { "\($0)" } ?? "-")")
            capture("thread-return-\(pass)")
        }
        root("artifacts")
        assertPage("page-return-3", expected: initialPage)
        if app.tabBars.firstMatch.exists {
            // Native compact toolbar buttons, not a harness route control.
            try compactToolbarButton("Next Tab").tap()
            capture("other-tab")
            try compactToolbarButton("Previous Tab").tap()
        } else {
            let other = app.buttons["artifacts-tab-dev-page"]
            if !other.isHittable { app.scrollViews["artifacts-tab-strip"].swipeLeft() }
            other.tap()
            capture("other-tab")
            let original = app.buttons["artifacts-tab-report"]
            if !original.isHittable { app.scrollViews["artifacts-tab-strip"].swipeRight() }
            original.tap()
        }
        assertPage("tab-return", expected: initialPage)
        if app.tabBars.firstMatch.exists {
            app.buttons["artifacts-show-overview"].tap()
            capture("overview")
            app.buttons["artifacts-tab-report"].tap()
        } else {
            app.typeKey("\\", modifierFlags: [.command, .shift])
            capture("overview")
            let card = app.buttons["artifacts-tab-report"]
            XCTAssertTrue(card.waitForExistence(timeout: 5))
            card.tap()
        }
        assertPage("overview-return", expected: initialPage)

        XCUIDevice.shared.press(.home)
        app.activate()
        assertPage("background-page-return", expected: initialPage)
        let returnedPage = app.webViews.firstMatch
        record("background-page-visible", returnedPage.exists && returnedPage.isHittable && !returnedPage.frame.isEmpty,
               "frame=\(returnedPage.frame)")
        capture("background-page-visible")
        try documentPlace(kind: "markdown", tabID: "plan", prefix: "READING_MARKDOWN_")
        try textPlace()
        try documentPlace(kind: "diff", tabID: "change", prefix: "READING_DIFF_")
        // Keep the original 20 checks and append both refresh paths.
        try pageReload(tabID: "report", name: "served-page-reload")
        try pageReload(tabID: "dev-page", name: "page-reload")
        for name in ["served-page-reload", "page-reload"] {
            XCTAssertTrue(results.contains { $0.hasPrefix(name + " pass ") }, "missing successful \(name) result")
        }
    }

    private func pageReload(tabID: String, name: String) throws {
        showTab(tabID)
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 15))
        var before = try pageY()
        for _ in 0..<6 where before < 500 {
            page.swipeUp()
            before = try pageY()
        }
        XCTAssertGreaterThan(before, 200)
        let generation = try marker("reading-place-web-generation")
        XCTAssertNotNil(UUID(uuidString: generation), "the before-reload document has no real generation nonce")
        capture(name + "-before")
        // Both shells publish artifacts-refresh; use the owner's hittable
        // match selection because compact UIKit exposes a duplicate.
        try compactToolbarButton("artifacts-refresh").tap()
        let changed = NSPredicate { _, _ in
            let prefix = "reading-place-web-generation "
            let marker = self.app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            guard marker.exists, marker.label.hasPrefix(prefix) else { return false }
            let value = String(marker.label.dropFirst(prefix.count))
            return UUID(uuidString: value) != nil && value != generation
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: nil)], timeout: 15), .completed,
                       "the actual reload control did not create a new document for \(tabID)")
        let after = try pageY()
        record(name, abs(after - before) < 3,
               "expected=\(before) actual=\(after) before-generation=\(generation) after-generation=\(try marker("reading-place-web-generation"))")
        capture(name)
    }

    private func showTab(_ id: String) {
        if app.tabBars.firstMatch.exists { app.buttons["artifacts-show-overview"].tap() }
        else { app.typeKey("\\", modifierFlags: [.command, .shift]) }
        // The simulator can drop a synthesized key press. Dragging for cards
        // on the page instead scrolls the page: open it with the button.
        if !app.descendants(matching: .any)["artifacts-overview"].waitForExistence(timeout: 3) {
            print("READING_PLACE_NOTE overview shortcut not delivered; using the overview button")
            if let button = try? compactToolbarButton("artifacts-show-overview") { button.tap() }
            XCTAssertTrue(app.descendants(matching: .any)["artifacts-overview"].waitForExistence(timeout: 5),
                          "the overview did not open for \(id)")
        }
        let card = app.buttons["artifacts-tab-\(id)"]
        func reachable() -> Bool { card.exists && card.isHittable }
        func scroll(towardsEnd: Bool) {
            // The overview's identifier lands on its title, outside the
            // scroll view, on both widths: a swipe there scrolls nothing.
            // Drag the cards themselves, right of an iPad's sidebar.
            let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.7))
            let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.35))
            if towardsEnd { low.press(forDuration: 0.05, thenDragTo: high) } else { high.press(forDuration: 0.05, thenDragTo: low) }
        }
        // The cards are lazy and the overview opens at the tab on show: a
        // card far from it is not in the tree until scrolled to, either way.
        _ = card.waitForExistence(timeout: 3)
        for _ in 0..<12 where !reachable() { scroll(towardsEnd: true) }
        for _ in 0..<24 where !reachable() { scroll(towardsEnd: false) }
        XCTAssertTrue(card.isHittable)
        card.tap()
    }

    /// The compact toolbar publishes each of its buttons twice, and only
    /// one of the two has a frame.
    private func compactToolbarButton(_ label: String) throws -> XCUIElement {
        let matches = app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label))
        let deadline = Date().addingTimeInterval(8)
        repeat {
            if let button = matches.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) {
                return button
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return try XCTUnwrap(nil as XCUIElement?, "no hittable \(label) button")
    }

    /// A text file is one UITextView, one element whatever its length, so
    /// its place is read from the mounted view's own offset.
    private func textPlace() throws {
        showTab("source")
        _ = try textOffset()
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.3))
        for _ in 0..<3 { from.press(forDuration: 0.01, thenDragTo: to) }
        let expected = try textOffset()
        record("text-start", expected > 200, "offset=\(expected)")
        capture("text-start")
        root("agents")
        root("artifacts")
        assertTextOffset("text-section-return", expected: expected)
        showTab("report")
        showTab("source")
        assertTextOffset("text-tab-return", expected: expected)
    }

    private func textOffset() throws -> Double {
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        return try XCTUnwrap(Double(marker("reading-place-text-offset")))
    }

    private func assertTextOffset(_ name: String, expected: Double) {
        // The view restores its offset on its first layout; the marker
        // samples every 100 ms, so allow it a few samples to catch up.
        var actual = -1.0
        let deadline = Date().addingTimeInterval(6)
        repeat { actual = (try? textOffset()) ?? -1 } while abs(actual - expected) >= 3 && Date() < deadline
        record(name, abs(actual - expected) < 3, "expected=\(expected) actual=\(actual)")
        capture(name)
    }

    private func documentPlace(kind: String, tabID: String, prefix: String) throws {
        showTab(tabID)
        let loaded = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", prefix)).firstMatch
        XCTAssertTrue(loaded.waitForExistence(timeout: 15))
        // The browser's parent identifier can replace descendants' IDs.
        // Pan inside the document area, then use actual text frames as oracle.
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.3))
        for _ in 0..<3 { from.press(forDuration: 0.01, thenDragTo: to) }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let bounds = app.frame.insetBy(dx: 0, dy: 80)
        let visible = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", prefix)).allElementsBoundByIndex.filter {
            let frame = $0.frame
            return !frame.isEmpty && frame.minY > bounds.minY + 8 && frame.maxY < bounds.maxY - 8
        }.sorted { $0.frame.minY < $1.frame.minY }
        let line = try XCTUnwrap(visible.dropFirst(visible.count / 2).first, "no visible distinctive \(kind) line")
        let label = line.label
        let expected = line.frame
        record("\(kind)-start", !label.contains(prefix + "000"), "line=\(label) frame=\(expected)")
        capture("\(kind)-start")
        root("agents")
        root("artifacts")
        assertLineFrame("\(kind)-section-return", label: label, expected: expected)
        showTab("report")
        showTab(tabID)
        assertLineFrame("\(kind)-tab-return", label: label, expected: expected)
    }

    private func assertLineFrame(_ name: String, label: String, expected: CGRect) {
        let line = app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 15))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let frame = line.frame
        let same = abs(frame.minX - expected.minX) < 3 && abs(frame.minY - expected.minY) < 3
            && abs(frame.width - expected.width) < 3 && abs(frame.height - expected.height) < 3
        record(name, same, "expected=\(expected) actual=\(frame) line=\(label)")
        capture(name)
    }

    private func root(_ section: String) {
        if app.tabBars.firstMatch.exists { app.tabBars.buttons[section.capitalized].tap() }
        else {
            let back = app.buttons["settings-back-to-tessera"]
            if back.exists, section != "settings" { back.tap() }
            app.buttons[section == "agents" ? "agent-sidebar-row" : "sidebar-navigation-\(section)"].tap()
        }
    }

    private func marker(_ id: String) throws -> String {
        // The marker's label is "<id> <value>": an enclosing accessibility
        // identifier replaces the marker's own, so the label carries both.
        let prefix = id + " "
        let element = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 15), "missing \(id)")
        let ready = NSPredicate { _, _ in element.label.count > prefix.count && !element.label.hasSuffix(" pending") }
        let waited = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 10)
        if waited != .completed {
            // Name every candidate: a hidden retained surface's marker can
            // win firstMatch over the visible one.
            let all = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).allElementsBoundByIndex
            let candidates = all.map { "[\($0.label) frame=\($0.frame) hittable=\($0.isHittable)]" }.joined(separator: " ")
            print("READING_PLACE_MARKER_TIMEOUT \(id) count=\(all.count) \(candidates)")
        }
        XCTAssertEqual(waited, .completed, "\(id) stayed pending")
        return String(element.label.dropFirst(prefix.count))
    }

    private func pageY() throws -> Double {
        // Wait for deceleration and the DEBUG marker's next JavaScript sample.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        return try XCTUnwrap(Double(marker("reading-place-web-scroll")))
    }

    private func threadRow() throws -> String {
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        return try marker("reading-place-thread-row")
    }

    /// The fixture's `history-N#part` row is the text "History message N …".
    private func readingRowText(_ rowID: String) -> XCUIElement? {
        guard rowID.hasPrefix("history-"), let hash = rowID.firstIndex(of: "#"),
              let number = Int(rowID[rowID.index(rowID.startIndex, offsetBy: 8)..<hash]) else { return nil }
        let text = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message \(number) ")).firstMatch
        return text.exists ? text : nil
    }

    private func assertPage(_ name: String, expected: Double) {
        do {
            let actual = try pageY()
            record(name, abs(actual - expected) < 3, "expected=\(expected) actual=\(actual)")
        } catch { record(name, false, "missing scrollY: \(error)") }
        capture(name)
    }

    private func record(_ name: String, _ passed: Bool, _ detail: String) {
        let line = "\(name) \(passed ? "pass" : "fail") \(detail)"
        results.append(line)
        print("READING_PLACE_RESULT \(line)")
        XCTAssertTrue(passed, line)
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

final class ArtifactsExternalChromeProbe: XCTestCase {
    /// Host-free EX-17 captures: the plain page must show black on white;
    /// the color-scheme-aware variant must show light text on a dark canvas.
    func testExternalPageCanvasInDarkAppearance() {
        continueAfterFailure = false
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        for darkSupport in [false, true] {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "external"
            app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_APPEARANCE"] = "dark"
            app.launchEnvironment["TESSERA_EXTERNAL_PREVIEW_DARK"] = darkSupport ? "1" : "0"
            app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launch()
            XCTAssertTrue(app.webViews.staticTexts["loaded from the device"].waitForExistence(timeout: 15))
            let capture = XCTAttachment(screenshot: app.screenshot())
            capture.name = darkSupport ? "external-dark-aware-canvas" : "external-default-white-canvas-in-dark-app"
            capture.lifetime = .keepAlways
            add(capture)
            app.terminate()
        }
    }

    func testExternalChromeAndBrowserMenuWithoutNetwork() {
        continueAfterFailure = false
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_ARTIFACTS_BROWSER_SCENE"] = "external-http"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let address = app.buttons["artifacts-address"]
        XCTAssertTrue(address.waitForExistence(timeout: 15))
        // The bar names the URL until the harness page loads, then its
        // <title>; either may be showing when it first appears. The editable
        // address always holds the URL.
        XCTAssertTrue(address.label.contains("http://example.test/article") || address.label.contains("external page"), address.label)
        XCTAssertTrue(address.label.contains("External · not secure"), address.label)
        address.tap()
        let field = app.textFields["artifacts-address-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue((field.value as? String ?? "").contains("http://example.test/article"), field.value as? String ?? "")
        app.buttons["artifacts-address-cancel"].tap()
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        let menu = app.buttons["artifacts-tab-menu"].firstMatch
        XCTAssertTrue(menu.exists)
        menu.tap()
        XCTAssertTrue(app.buttons["Open in Safari"].waitForExistence(timeout: 5))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "external-http-phone-or-tablet"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// One tap on a link in a settled Agent Center transcript opens it. The
    /// `selection` scene's opener raises a notice naming the target; a miss
    /// on the first tap (reported on device) would leave no notice.
    func testAgentTranscriptLinkOpensOnTheFirstTap() {
        continueAfterFailure = false
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "selection"
        app.launch()
        defer { app.terminate() }
        let link = app.links.matching(NSPredicate(format: "label CONTAINS %@", "localhost:8001")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 30), "the bare localhost URL should render as a link")
        // Settle: no scroll in flight, so a tap is a tap rather than a stop.
        // On a loaded simulator one hittability check alone takes ~5 s.
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: link)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 30), .completed, "the link never became hittable")
        Thread.sleep(forTimeInterval: 1.5)
        link.tap()
        let notice = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "fixture: open")).firstMatch
        let opened = notice.waitForExistence(timeout: 15)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "agent-transcript-link-first-tap"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(opened, "the first tap on a transcript link must open it")
        XCTAssertTrue(notice.label.contains("8001"), notice.label)
        // Exactly once: the fixture numbers each open.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(notice.label.contains("open #1 "), notice.label)
        app.alerts.buttons["OK"].tap()

        // The long-press menu is the terminal's: open and copy, and no Safari
        // or preview for a remote loopback address.
        link.press(forDuration: 1.2)
        // A context menu (iPhone) or an edit menu (iPad, where the press is
        // recovered from SwiftUI's container) carries the same actions.
        let copyLink = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR label == %@", "Copy Link", "Copy Link")).firstMatch
        let found = copyLink.waitForExistence(timeout: 15)
        let menu = XCTAttachment(screenshot: app.screenshot())
        menu.name = "agent-transcript-link-menu"; menu.lifetime = .keepAlways; add(menu)
        XCTAssertTrue(found, "a transcript link offers Copy Link")
        // Case-insensitive: the design branch capitalizes menu titles.
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@", "open in Safari")).firstMatch.exists)
        // Dismiss on plain text: the screen's centre can be the menu's Open.
        // Prose renders as one text view per run (a static text per
        // paragraph under the legacy SwiftUI prose); this paragraph follows a
        // tool call, so its run holds it alone.
        let prose = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "Nothing else changed")).firstMatch
        let plain = prose.exists ? prose
            : app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Nothing else changed")).firstMatch
        // The open menu's dismissal layer makes the text report not
        // hittable (iPad and iPhone), so tap where it is.
        plain.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "fixture: open #2")).firstMatch.exists,
                       "a press on a link must not open it")

        // Plain paragraphs stay selectable now that selection is per leaf.
        XCTAssertTrue(plain.exists)
        plain.press(forDuration: 1.2)
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 15), "a plain transcript paragraph still selects")
        let selection = XCTAttachment(screenshot: app.screenshot())
        selection.name = "agent-transcript-plain-selection"; selection.lifetime = .keepAlways; add(selection)
    }
}
