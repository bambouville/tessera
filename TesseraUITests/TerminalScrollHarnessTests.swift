import XCTest
import CoreFoundation
import notify

/// Launch arguments that mark this release's What's New card as seen. A
/// version above any real release keeps working when the card's version
/// moves on; naming the current one broke every shell test at each bump.
let skipsWhatsNewArguments = ["-tessera.pref.lastSeenWhatsNewVersion", "999"]

/// The iPhone Duo simulator. Its typed keys never reach the app's scene: a
/// tapped system text field reports no keyboard focus to XCUITest, and
/// `typeKey` leaves both that field and the first-responder terminal empty.
var isIPhoneDuoSimulator: Bool {
    ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4"
}

extension XCUIApplication {
    /// A root tab of the compact shell. Phones list the tabs in a tab bar, but
    /// iPhone Duo's TabView draws a trailing rail that XCUITest exposes as
    /// plain buttons outside any TabBar, so take the trailing-most button with
    /// the tab's label there. Waits up to `timeout` for either shape.
    func compactRootTab(_ label: String, timeout: TimeInterval = 10) -> XCUIElement {
        let barTab = tabBars.buttons[label.capitalized]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if barTab.exists { return barTab }
            if let railTab = trailingRailButton(label.capitalized) { return railTab }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return barTab
    }

    /// Sends the app to the background and reports whether it left the
    /// foreground. The iPhone Duo simulator on iOS 27.1 can ignore
    /// XCUIDevice's Home press outright; activating SpringBoard backgrounds
    /// the app the way the Home gesture does.
    @discardableResult
    func sendToBackground(timeout: TimeInterval = 5) -> Bool {
        XCUIDevice.shared.press(.home)
        if waitToLeaveForeground(timeout: timeout) { return true }
        XCUIApplication(bundleIdentifier: "com.apple.springboard").activate()
        return waitToLeaveForeground(timeout: timeout)
    }

    private func waitToLeaveForeground(timeout: TimeInterval) -> Bool {
        let left = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "state != %d", XCUIApplication.State.runningForeground.rawValue),
            object: self
        )
        return XCTWaiter.wait(for: [left], timeout: timeout) == .completed
    }

    private func trailingRailButton(_ label: String) -> XCUIElement? {
        let window = windows.firstMatch.frame
        guard !window.isEmpty else { return nil }
        return buttons.matching(NSPredicate(format: "label == %@", label))
            .allElementsBoundByIndex
            .filter { $0.exists && $0.frame.minX >= window.maxX - 96 }
            .max { $0.frame.minX < $1.frame.minX }
    }
}

extension XCUIElement {
    /// Taps a text field and waits until it holds keyboard focus. `typeText`
    /// checks focus once, but on a loaded simulator the software keyboard has
    /// taken over ten seconds to come up after the tap; one more tap covers a
    /// tap that landed while the field was still settling.
    func tapForKeyboardFocus(timeout: TimeInterval = 15) -> Bool {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<2 {
            tap()
            let expectation = XCTNSPredicateExpectation(predicate: focused, object: self)
            if XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed { return true }
        }
        return false
    }

    /// Waits for a text field to read `expected`. A typed key can reach the
    /// field after `typeKey` returns: on a loaded iOS 27 iPad a read straight
    /// after the key found the text one character short, while the run's
    /// screen recording shows the character in the field moments later. The
    /// same load has made one lookup of the field take over 4 s.
    func waitForTextValue(_ expected: String, timeout: TimeInterval = 15) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}

final class SetupFlowPresentationHarnessTests: XCTestCase {
    func testNearbyZeroGrantReviewAndConfigureLater() { exercise(mode: "nearby") }
    func testQRCopySelectionReview() { exercise(mode: "qr") }
    func testLargeTextReviewAndRecovery() { exercise(mode: "nearby", large: true) }

    private func exercise(mode: String, large: Bool = false) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SETUP_FLOW_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SETUP_FLOW_MODE"] = mode
        app.launchEnvironment["TESSERA_SETUP_FLOW_LARGE_TEXT"] = large ? "1" : "0"
        app.launch()
        defer { app.terminate() }
        func capture(_ stage: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "setup-\(mode)-\(large ? "accessibility" : "standard")-\(stage)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        func tap(_ identifier: String) {
            let button = app.buttons[identifier]
            XCTAssertTrue(button.waitForExistence(timeout: 8), identifier)
            for _ in 0..<10 {
                if button.isHittable && app.frame.contains(button.frame) { break }
                app.swipeUp()
            }
            XCTAssertTrue(button.isHittable, identifier)
            button.tap()
        }
        XCTAssertTrue(app.staticTexts["harness.code"].waitForExistence(timeout: 8))
        capture("verify")
        if large {
            tap("harness.reject")
            capture("mismatch")
            tap("Start Again")
        }
        tap("harness.match")
        capture("hosts")
        let next = app.buttons["Next: Choose Data"]
        XCTAssertEqual(next.isEnabled, mode == "nearby", "Zero grants allowed nearby; empty copy disallowed for QR")
        if mode == "qr" {
            tap("harness.grant.11111111-1111-1111-1111-111111111111")
            tap("harness.grant.22222222-2222-2222-2222-222222222222")
        }
        tap("Next: Choose Data")
        capture("include")
        tap("Next: Review Transfer")
        capture("review")
        tap("harness.approve")
        capture("receipt")
        tap("harness.configure")
        XCTAssertTrue(app.staticTexts["harness.configured"].exists)
        capture("configure")
    }
}

final class QRLiveFixtureInspectionTests: XCTestCase {
    func testPerformApprovedFixtureStep() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["TESSERA_QR_INSPECT"] == "1",
              let step = env["TESSERA_QR_STEP"] else {
            throw XCTSkip("Opt-in native driver for the disposable QR fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.bambouville.TesseraApp")
        XCTAssertEqual(app.state, .runningForeground)
        // The live terminal cursor keeps XCTest's animation-idle heuristic
        // busy. Disable only that runner heuristic, not product animations.
        // Availability is checked because this is a simulator-only test hook.
        if app.responds(to: NSSelectorFromString("setIdleAnimationWaitEnabled:")) {
            app.setValue(false, forKey: "idleAnimationWaitEnabled")
        }
        func tap(_ label: String) {
            let button = app.buttons[label]
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing fixture control: \(label)")
            button.tap()
        }
        // iPad's More menu names the item session-continuity-menu; the compact
        // bar's overflow names it session-more-continue.
        func openContinuityFromSessionBar() {
            if app.buttons["session-more"].exists {
                tap("session-more")
                if app.buttons["session-more-continue"].waitForExistence(timeout: 2) { tap("session-more-continue") }
                else { tap("session-continuity-menu") }
            } else { tap("session-continuity-menu") }
        }
        switch step {
        case "remove-fixture-and-open-scan", "open-scan":
            if step == "remove-fixture-and-open-scan" {
                // Only the imported host on this disposable recipient. Keep
                // its generated local key so the retry proves a new model save.
                tap("Hosts")
                let fixture = app.staticTexts["QR live VPS"].firstMatch
                XCTAssertTrue(fixture.waitForExistence(timeout: 5))
                fixture.press(forDuration: 1)
                tap("Remove…")
                tap("Remove Host")
                XCTAssertTrue(fixture.waitForNonExistence(timeout: 5))
            }
            tap("Settings")
            tap("Sync & Continuity")
            let scan = app.buttons["Scan Pairing Code"]
            for _ in 0..<8 where !scan.isHittable { app.swipeUp() }
            tap("Scan Pairing Code")
        case "enter-invitation":
            let invitation = try XCTUnwrap(env["TESSERA_QR_INVITATION"])
            let field = app.textViews["pairing.manual-text"]
            if !field.isHittable { tap("Enter a Pairing Code Instead") }
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText(invitation)
            tap("Use Code")
        case "import": tap("pairing.import")
        case "landscape":
            XCUIDevice.shared.orientation = .landscapeLeft
            let geometry = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in app.frame.width > app.frame.height },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [geometry], timeout: 5), .completed)
        case "reopen":
            XCTAssertTrue(app.staticTexts.matching(identifier: "QR live VPS").firstMatch.exists)
            tap("Reopen")
        case "trust-fixture":
            let fingerprint = try XCTUnwrap(env["TESSERA_QR_EXPECTED_HOST_FINGERPRINT"])
            let digest = String(fingerprint.dropFirst("SHA256:".count))
            XCTAssertTrue(fingerprint.hasPrefix("SHA256:") && digest.count == 43)
            XCTAssertEqual(Data(base64Encoded: digest + "=")?.count, 32)
            XCTAssertTrue(app.staticTexts["192.0.2.10:2222"].exists)
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(
                format: "label == %@ OR label == %@", fingerprint, fingerprint + "="
            )).firstMatch.exists, "Fixture host key must match independently verified full fingerprint")
            tap("Trust & Connect")
            XCTAssertTrue(app.buttons["Trust & Connect"].waitForNonExistence(timeout: 10))
        case "offer":
            XCTAssertTrue(app.staticTexts["QR live VPS"].exists)
            if app.buttons["Hide Keyboard"].isHittable { tap("Hide Keyboard") }
            openContinuityFromSessionBar()
            tap("session-continuity-setup")
        case "verify":
            let expected = try XCTUnwrap(env["TESSERA_QR_EXPECTED_SAS"])
            let code = app.staticTexts["pairing.security-code"]
            XCTAssertTrue(code.waitForExistence(timeout: 10))
            XCTAssertEqual(code.label.filter(\.isNumber), expected)
            tap("pairing.codes-match")
        case "choose-data": tap("Next: Choose Data")
        case "select-and-review":
            tap("Next: Choose Data")
            tap("pairing.optional.trustedHostKeys")
            tap("Next: Review Transfer")
        case "review": tap("Next: Review Transfer")
        case "verify-and-select":
            let expected = try XCTUnwrap(env["TESSERA_QR_EXPECTED_SAS"])
            let code = app.staticTexts["pairing.security-code"]
            XCTAssertTrue(code.waitForExistence(timeout: 10))
            XCTAssertEqual(code.label.filter(\.isNumber), expected)
            tap("pairing.codes-match")
            tap("Next: Choose Data")
            tap("pairing.optional.trustedHostKeys")
            tap("Next: Review Transfer")
        case "approve":
            XCTAssertTrue(app.staticTexts.matching(identifier: "QR live VPS").firstMatch.exists)
            tap("pairing.approve")
        case "done": tap("Done")
        case "restart-offer":
            tap("Done")
            openContinuityFromSessionBar()
            tap("session-continuity-setup")
        default: XCTFail("Unknown fixture step")
        }
        print("QR_FIXTURE_NATIVE_UI_BEGIN\n\(app.debugDescription)\nQR_FIXTURE_NATIVE_UI_END")
    }

    func testInspectRunningFixtureWithoutLaunchingOrConnecting() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_QR_INSPECT"] == "1" else {
            throw XCTSkip("Read-only inspection of an explicitly selected disposable QR fixture")
        }
        let app = XCUIApplication(bundleIdentifier: "com.bambouville.TesseraApp")
        XCTAssertEqual(app.state, .runningForeground)
        print("QR_FIXTURE_NATIVE_UI_BEGIN\n\(app.debugDescription)\nQR_FIXTURE_NATIVE_UI_END")
    }
}

final class CompactNavigationTransitionHarnessTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("compact navigation transition harness requires iPad")
        }
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    func testProductionShellTransitionMatrixRoundTrips() throws {
        launch(initialSize: "regular", initialRoute: "hosts")

        // Hosts is represented by nil regular selection. It must reset a stale
        // compact root to Hosts without persisting that presentation choice.
        let viewAll = app.buttons["View All Hosts"]
        XCTAssertTrue(viewAll.waitForExistence(timeout: 5))
        tapCenter(viewAll)
        assertRoundTrip(
            compactTab: "hosts",
            regularVisible: app.descendants(matching: .any)["hosts-landing-page"],
            compactVisible: app.descendants(matching: .any)["hosts-landing-page"],
            route: "Hosts"
        )

        tapCenter(app.buttons["sidebar-navigation-settings"])
        tapSettingsSection("keys", title: "Keys")
        assertRoundTrip(
            compactTab: "settings",
            regularVisible: app.buttons["+ Generate"],
            compactVisible: app.buttons["+ Generate"],
            route: "Keys",
            screenshotPath: "/tmp/tessera-compact-navigation-transition-current.png"
        )

        tapSettingsSection("known-hosts", title: "Known Hosts")
        assertRoundTrip(
            compactTab: "settings",
            regularVisible: app.buttons["Export"],
            compactVisible: app.descendants(matching: .any)["known-hosts-page"],
            route: "Known Hosts"
        )

        tapSettingsSection("appearance", title: "Appearance")
        assertRoundTrip(
            compactTab: "settings",
            regularVisible: app.buttons["settings-section-appearance"],
            compactVisible: app.staticTexts["Appearance"].firstMatch,
            route: "Settings"
        )

        tapCenter(app.buttons["settings-back-to-tessera"])
        tapCenter(app.buttons["sidebar-navigation-artifacts"])
        assertRoundTrip(
            compactTab: "artifacts",
            regularVisible: app.descendants(matching: .any)["artifacts-page"],
            compactVisible: app.descendants(matching: .any)["artifacts-page"],
            route: "Artifacts"
        )

        tapCenter(app.buttons["agent-sidebar-row"])
        assertRoundTrip(
            compactTab: "agents",
            regularVisible: app.descendants(matching: .any)["agent-center-page"],
            compactVisible: app.descendants(matching: .any)["agent-center-page"],
            route: "Agent Center"
        )

        // A saved host remains the same selected editor across both shells.
        tapCenter(app.buttons["View All Hosts"])
        let hostSidebarRow = app.buttons[
            "sidebar-host-C011CA7E-0000-4000-8000-000000000001"
        ]
        XCTAssertTrue(hostSidebarRow.waitForExistence(timeout: 5))
        tapCenter(hostSidebarRow)
        assertRoundTrip(
            compactTab: "hosts",
            regularVisible: app.buttons["Connect"],
            compactVisible: app.buttons["Save"],
            route: "Host editor"
        )

    }

    func testSettingsSidebarSearchRemembersPageAndRestoresHostSelection() throws {
        launch(initialSize: "regular", initialRoute: "hosts")
        let host = app.buttons["sidebar-host-C011CA7E-0000-4000-8000-000000000001"]
        tapCenter(host)
        XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 5))
        tapCenter(app.buttons["sidebar-navigation-settings"])
        XCTAssertTrue(app.buttons["settings-back-to-tessera"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["sidebar-navigation-artifacts"].exists)
        XCTAssertTrue(app.navigationBars["Appearance"].exists)

        tapSettingsSection("terminal", title: "Terminal")
        XCTAssertTrue(app.navigationBars["Terminal"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings-section-appearance"].exists, "search filters categories")
        tapCenter(app.buttons["settings-back-to-tessera"])
        XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 5), "back restores the host editor")
        tapCenter(app.buttons["sidebar-navigation-settings"])
        XCTAssertTrue(app.navigationBars["Terminal"].waitForExistence(timeout: 5), "reopening remembers the page")
    }

    func testCompactSettingsPushesFilteredCategoryWithNativeBack() throws {
        launch(initialSize: "compact", initialRoute: "hosts")
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        tapSettingsSection("terminal", title: "Terminal")
        XCTAssertTrue(app.navigationBars["Terminal"].waitForExistence(timeout: 5))
        app.navigationBars["Terminal"].buttons.firstMatch.tap()
        XCTAssertTrue(app.textFields["settings-search"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["settings-section-terminal"].exists)
        XCTAssertFalse(app.buttons["settings-section-security"].exists)
    }

    func testSidebarDeleteIsRequestedAndStillConfirms() throws {
        launch(initialSize: "regular", initialRoute: "hosts")
        let host = app.buttons["sidebar-host-C011CA7E-0000-4000-8000-000000000001"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Delete navigation fixture host"].isHittable)
        host.swipeLeft()
        let delete = app.buttons["Delete navigation fixture host"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(host.exists, "cancel keeps the host")
        tapCenter(app.buttons["sidebar-edit"])
        XCTAssertEqual(app.buttons["sidebar-edit"].label, "Done")
        tapCenter(app.buttons["sidebar-edit"])
        XCTAssertEqual(app.buttons["sidebar-edit"].label, "Edit")
    }

    func testSidebarSectionsCollapseWithoutChangingSelection() throws {
        launch(initialSize: "regular", initialRoute: "hosts")
        let host = app.buttons["sidebar-host-C011CA7E-0000-4000-8000-000000000001"]
        tapCenter(host)
        tapCenter(app.buttons["sidebar-section-hosts"])
        XCTAssertFalse(host.exists)
        XCTAssertTrue(app.buttons["Connect"].exists, "collapsing a group keeps its selected detail")
        tapCenter(app.buttons["sidebar-section-hosts"])
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        let active = app.buttons["sidebar-section-active"]
        tapCenter(active)
        XCTAssertEqual(active.value as? String, "Collapsed")
        tapCenter(active)
        XCTAssertEqual(active.value as? String, "Expanded")
    }

    func testSelectedLiveSessionRoundTripDoesNotRestartItsTask() throws {
        launch(initialSize: "regular", initialRoute: "session")

        XCTAssertTrue(app.buttons["Connection Status"].waitForExistence(timeout: 10))
        assertSessionViewTaskStartCount(1)
        assertConnectCallCount(1)
        assertRoundTrip(
            compactTab: "sessions",
            regularVisible: app.buttons["Connection Status"],
            compactVisible: app.buttons["Back — Session Keeps Running"],
            route: "live session",
            checkSessionTask: true
        )
        assertConnectCallCount(1)
        XCTAssertTrue(
            app.staticTexts["Idle"].exists,
            "the fixture session must remain idle; width changes cannot connect it"
        )
    }

    func testCompactFirstLaunchKeepsCompactRootNavigationUsable() throws {
        launch(initialSize: "compact", initialRoute: "hosts")

        assertSelectedTab("hosts", route: "compact-first Hosts")
        XCTAssertTrue(
            app.staticTexts["navigation fixture host"].waitForExistence(timeout: 10)
        )

        app.tabBars.buttons["Sessions"].tap()
        assertSelectedTab("sessions", route: "compact-first Sessions")
        XCTAssertTrue(
            app.staticTexts["navigation fixture session"].waitForExistence(timeout: 5)
        )
    }

    func testCompactTabsIncludeAgentsAndArtifacts() throws {
        launch(initialSize: "compact", initialRoute: "hosts")

        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(
            app.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["Hosts", "Sessions", "Agents", "Artifacts", "Settings"]
        )
        app.tabBars.buttons["Agents"].tap()
        assertSelectedTab("agents", route: "Agents tab")
        XCTAssertTrue(app.descendants(matching: .any)["agent-center-page"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Artifacts"].tap()
        assertSelectedTab("artifacts", route: "Artifacts tab")
        XCTAssertTrue(app.staticTexts["Your work, open here"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Sessions"].tap()
        assertSelectedTab("sessions", route: "Sessions tab")
        XCTAssertTrue(app.staticTexts["navigation fixture session"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.buttons["Keys"].exists)
    }

    func testCompactTabsHideAgentsWhileAgentCenterIsOff() throws {
        launch(initialSize: "compact", initialRoute: "hosts", agentCenterEnabled: false)

        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(
            app.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["Hosts", "Sessions", "Artifacts", "Settings"]
        )
        app.tabBars.buttons["Artifacts"].tap()
        assertSelectedTab("artifacts", route: "Artifacts without Agent Center")
        XCTAssertTrue(app.staticTexts["Your work, open here"].waitForExistence(timeout: 5))
    }

    func testLegacySelectionsRouteToSettingsAcrossShells() throws {
        for size in ["regular", "compact"] {
            for route in ["keys", "known-hosts", "tunnels"] {
                launch(initialSize: size, initialRoute: route)
                let destination: XCUIElement
                switch route {
                case "keys": destination = app.buttons["+ Generate"].firstMatch
                case "known-hosts": destination = app.buttons["Export"].firstMatch
                // Tunnels' pages are artifact tabs now.
                default: destination = app.descendants(matching: .any)["artifacts-page"].firstMatch
                }
                XCTAssertTrue(destination.waitForExistence(timeout: 10), "legacy \(route) in \(size)")
                if size == "compact" {
                    assertSelectedTab(route == "tunnels" ? "artifacts" : "settings", route: "legacy \(route)")
                }
                app.terminate()
            }
        }
    }

    private func launch(initialSize: String, initialRoute: String, agentCenterEnabled: Bool = true) {
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_INITIAL_SIZE"] = initialSize
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_INITIAL_ROUTE"] = initialRoute
        // Hold every forever animation (launch-overlay halo, status-dot
        // pulses) static: each width toggle otherwise pays two 60 s XCUITest
        // idle timeouts, ~16 minutes across this class.
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launchArguments += [
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
            "-tessera.pref.agentCenterEnabled", agentCenterEnabled ? "YES" : "NO",
        ] + skipsWhatsNewArguments
        app.launch()
    }

    private func assertRoundTrip(
        compactTab: String,
        regularVisible: XCUIElement,
        compactVisible: XCUIElement,
        route: String,
        screenshotPath: String? = nil,
        checkSessionTask: Bool = false
    ) {
        XCTAssertTrue(
            regularVisible.waitForExistence(timeout: 5),
            "regular \(route) destination is not visible before resizing"
        )

        toggleWidth(to: "compact")
        if checkSessionTask {
            assertSessionViewTaskStartCount(1)
            assertConnectCallCount(1)
        }
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 5))
        assertSelectedTab(compactTab, route: route)
        XCTAssertTrue(
            compactVisible.waitForExistence(timeout: 5),
            "compact \(route) destination is not visible after resizing"
        )

        if let screenshotPath {
            let screenshot = XCUIScreen.main.screenshot().pngRepresentation
            try? screenshot.write(to: URL(fileURLWithPath: screenshotPath))
        }

        toggleWidth(to: "regular")
        if checkSessionTask {
            assertSessionViewTaskStartCount(1)
            assertConnectCallCount(1)
        }
        let returnScreenshot = XCUIScreen.main.screenshot().pngRepresentation
        try? returnScreenshot.write(
            to: URL(fileURLWithPath: "/tmp/tessera-compact-navigation-return-current.png")
        )
        XCTAssertTrue(
            (compactTab == "settings"
                ? app.buttons["settings-back-to-tessera"]
                : app.buttons["sidebar-navigation-artifacts"]).waitForExistence(timeout: 5),
            "regular shell did not return after round-tripping \(route)"
        )
        XCTAssertTrue(
            regularVisible.waitForExistence(timeout: 5),
            "regular \(route) destination changed during the compact round trip"
        )
    }

    private func assertSessionViewTaskStartCount(
        _ expectedCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let count = app.staticTexts["compact-navigation-session-task-start-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5), file: file, line: line)
        let predicate = NSPredicate(format: "label == %@", String(expectedCount))
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: count)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 5),
            .completed,
            "width transition remounted the live SessionView",
            file: file,
            line: line
        )
    }

    private func assertConnectCallCount(
        _ expectedCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let count = app.staticTexts["compact-navigation-connect-call-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5), file: file, line: line)
        let predicate = NSPredicate(format: "label == %@", String(expectedCount))
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: count)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 5),
            .completed,
            "width transition initiated an additional connection or missed the baseline",
            file: file,
            line: line
        )
    }

    private func toggleWidth(to expectedSize: String) {
        let sizeState = app.staticTexts["compact-navigation-harness-size"]
        XCTAssertTrue(sizeState.waitForExistence(timeout: 5))
        let notification = "com.bambouville.TesseraApp.tests.compact-navigation.\(expectedSize)"
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(notification as CFString),
            nil,
            nil,
            true
        )
        let predicate = NSPredicate(format: "label == %@", expectedSize)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: sizeState)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
    }

    private func assertSelectedTab(_ label: String, route: String) {
        let tab = app.tabBars.buttons[label.capitalized]
        XCTAssertTrue(tab.waitForExistence(timeout: 5), "missing \(label) tab for \(route)")
        let deadline = Date().addingTimeInterval(5)
        while !tab.isSelected && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(tab.isSelected, "\(route) mapped to the wrong compact tab")
    }

    private func tapSettingsSection(_ identifier: String, title: String) {
        let search = app.textFields["settings-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        if let value = search.value as? String, value != search.placeholderValue {
            search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        search.typeText(title + "\n")
        tapCenter(app.buttons["settings-section-\(identifier)"])
    }

    /// XCUITest can retain an invalid semantic hit point after the DEBUG
    /// harness changes only horizontalSizeClass. A screen-coordinate tap at
    /// the element's current accessibility frame still exercises the actual
    /// SwiftUI hit-test and fails downstream if another layer intercepts it.
    private func tapCenter(
        _ element: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        let frame = element.frame
        let appFrame = app.frame
        XCTAssertFalse(frame.isEmpty, file: file, line: line)
        XCTAssertTrue(appFrame.intersects(frame), file: file, line: line)
        app.coordinate(
            withNormalizedOffset: CGVector(
                dx: (frame.midX - appFrame.minX) / appFrame.width,
                dy: (frame.midY - appFrame.minY) / appFrame.height
            )
        ).tap()
    }
}

/// Production presentation coverage for OpenSSH import. The previous
/// SwiftUI fileImporter silently ignored taps when mounted beneath Tessera's
/// custom key modal on iOS 26.
final class KeyImportPickerHarnessTests: XCTestCase {
    private var app: XCUIApplication!

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    /// iOS 27 reports the picker's bar-button Cancel as a plain element
    /// rather than a Button, so match it by name at any element type.
    private func systemPickerCancel(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["Cancel"].firstMatch
    }

    /// The first presentation cold-starts the out-of-process picker service.
    /// On a freshly booted simulator under load that alone has taken 8.6 s
    /// before the remote view began loading; a warm picker presents at once.
    private static let coldPickerTimeout: TimeInterval = 30
    /// Browsing On My iPhone/iPad the first time waits on fileproviderd. After
    /// the lane's other picker tests on a fresh iPhone, the key file has
    /// taken 49-156 s to show.
    private static let pickerBrowseTimeout: TimeInterval = 300
    /// A picker row still the deepest this long after its tap is tapped again.
    private static let pickerRetapInterval: TimeInterval = 15
    /// iPhone's picker opens Tessera's folder itself; its root waits this long.
    private static let pickerSelfOpeningRootInterval: TimeInterval = 60

    func testDocumentPickerCancelsAndReopens() {
        XCUIDevice.shared.orientation = XCUIDevice.shared.supportsPointerInteraction ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_INITIAL_SIZE"] = "compact"
        app.launchArguments += [
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
        ] + skipsWhatsNewArguments
        app.launch()

        let settingsTab = app.compactRootTab("settings")
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))
        settingsTab.tap()
        let keysSection = app.buttons["settings-section-keys"]
        let search = app.textFields["settings-search"]
        search.tap()
        search.typeText("Keys\n")
        XCTAssertTrue(keysSection.waitForExistence(timeout: 5))
        keysSection.tap()

        let importButton = app.buttons["Import"].firstMatch
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        importButton.tap()

        let chooseFile = app.buttons["Choose File…"]
        XCTAssertTrue(chooseFile.waitForExistence(timeout: 5))

        for attempt in 1...2 {
            chooseFile.tap()
            // The picker exposes different container identifiers between
            // iPad's split browser and iPhone's compact browser. Its system
            // Cancel action is stable on both; Tessera's own action is the
            // distinct lowercase "cancel" label.
            let cancel = systemPickerCancel(in: app)
            XCTAssertTrue(
                cancel.waitForExistence(timeout: attempt == 1 ? Self.coldPickerTimeout : 10),
                "system document picker did not present on attempt \(attempt)"
            )

            cancel.tap()
            XCTAssertTrue(
                chooseFile.waitForExistence(timeout: 5),
                "OpenSSH import did not recover after cancelling attempt \(attempt)"
            )
        }
    }

    /// Presenting is not enough: the picker has to hand a chosen file back.
    /// run-system-presentation-tests.sh seeds an unencrypted OpenSSH key into
    /// Tessera's Documents, which Files lists under On My iPhone/iPad › Tessera.
    func testDocumentPickerImportsSeededKey() throws {
        guard let fileName = ProcessInfo.processInfo.environment["TESSERA_KEY_IMPORT_SEEDED_FILE"] else {
            throw XCTSkip("driven by run-system-presentation-tests.sh, which seeds the key file")
        }
        XCUIDevice.shared.orientation = XCUIDevice.shared.supportsPointerInteraction ? .landscapeLeft : .portrait
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_INITIAL_SIZE"] = "compact"
        app.launchArguments += [
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
        ] + skipsWhatsNewArguments
        app.launch()

        let settingsTab = app.compactRootTab("settings")
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))
        settingsTab.tap()
        let keysSection = app.buttons["settings-section-keys"]
        let search = app.textFields["settings-search"]
        search.tap()
        search.typeText("Keys\n")
        XCTAssertTrue(keysSection.waitForExistence(timeout: 5))
        keysSection.tap()
        let importButton = app.buttons["Import"].firstMatch
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        importButton.tap()
        let chooseFile = app.buttons["Choose File…"]
        XCTAssertTrue(chooseFile.waitForExistence(timeout: 5))
        chooseFile.tap()
        XCTAssertTrue(
            systemPickerCancel(in: app).waitForExistence(timeout: Self.coldPickerTimeout),
            "system document picker did not present"
        )

        // iPhone's browser has a Browse tab; iPad's sidebar lists locations.
        let browse = app.buttons.matching(identifier: "Browse").firstMatch
        let browsesFromTab = browse.exists && browse.isHittable
        if browsesFromTab {
            browse.tap()
        }
        try chooseInPicker(fileName, opensFolderItself: browsesFromTab)

        // The file name is also a row in the picker; only read it from the
        // modal once the picker has gone.
        XCTAssertTrue(
            app.staticTexts[fileName].waitForExistence(timeout: 10),
            "the chosen key file never reached the import modal"
        )
        let modalImport = app.buttons.matching(identifier: "Import").allElementsBoundByIndex
            .filter { $0.frame.minY > chooseFile.frame.maxY }
            .last
        let confirm = try XCTUnwrap(modalImport, "import modal has no import action")
        confirm.tap()
        XCTAssertTrue(
            app.staticTexts["Import OpenSSH Key"].waitForNonExistence(timeout: 10),
            "importing the chosen key did not close the modal"
        )
    }

    /// Browses to the key file and chooses it, tapping the deepest row on
    /// screen once it holds still. Browsing waits on fileproviderd, which a
    /// fresh simulator has not asked for local storage yet, and the cold
    /// picker drops taps that land while its rows animate in: iPhone has
    /// held On My iPhone selected, unopened, for 90 s, and iPad has sat on
    /// the folder with the key file unchosen. Once the provider answers it
    /// can also open Tessera's folder on its own. So a row is tapped again
    /// only while it is still the deepest one, 15 s after its last tap.
    ///
    /// iPhone's Browse tab does open the folder itself, and On My iPhone
    /// tapped meanwhile has only stayed selected: six taps 15 s apart held
    /// the folder back to 110 s, against 16-52 s untouched. There the
    /// picker's own opening counts as the root's first tap, retried each 60 s.
    private func chooseInPicker(_ fileName: String, opensFolderItself: Bool) throws {
        let picker = systemPickerCancel(in: app)
        // Deepest first, and cells only: the open folder's title is a
        // "Tessera, Actions Menu" button whose menu hides the file.
        let rows = [fileName, "Tessera,", "On My "].map { NSPredicate(format: "label BEGINSWITH %@", $0) }
        let root = rows.count - 1
        let deadline = Date().addingTimeInterval(Self.pickerBrowseTimeout)
        var lastTap: (depth: Int, at: Date)? = opensFolderItself ? (root, Date()) : nil
        func retapInterval(_ depth: Int) -> TimeInterval {
            depth == root && opensFolderItself ? Self.pickerSelfOpeningRootInterval : Self.pickerRetapInterval
        }
        while Date() < deadline {
            if !picker.exists { return }
            if let found = deepestSettledRow(rows),
               lastTap.map({ found.depth < $0.depth
                   || (found.depth == $0.depth && Date().timeIntervalSince($0.at) >= retapInterval(found.depth)) }) ?? true {
                found.row.tap()
                lastTap = (found.depth, Date())
                // The chosen file dismisses the picker, and a row query that
                // lands on its leaving view fails on a dead element.
                if found.depth == 0, picker.waitForNonExistence(timeout: Self.pickerRetapInterval) { return }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        add(XCTAttachment(string: app.debugDescription))
        let tapped = lastTap.map { ["the key file", "Tessera's folder", "On My iPhone/iPad"][$0.depth] } ?? "nothing"
        XCTFail("the document picker stayed up; deepest row tapped or left to the picker: \(tapped)")
        throw XCTestError(.failureWhileWaiting)
    }

    /// A row that has not moved for half a second has finished animating in.
    private func deepestSettledRow(_ rows: [NSPredicate]) -> (depth: Int, row: XCUIElement)? {
        for (depth, predicate) in rows.enumerated() {
            guard let row = app.cells.matching(predicate).allElementsBoundByIndex.first(where: \.isHittable) else {
                continue
            }
            let frame = row.frame
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            return row.isHittable && row.frame == frame ? (depth, row) : nil
        }
        return nil
    }
}

/// Fast end-to-end check for Tessera's indirect-pointer scroll wiring.
///
/// The app launches a DEBUG-only, host-free TerminalSurfaceBound with 500
/// deterministic rows. The oracle is its real UIScrollView content offset,
/// projected through accessibility as `bottom` / `history`; Metal screenshots,
/// external typing, and live-session idle waits are intentionally absent.
final class TerminalScrollHarnessTests: XCTestCase {
    func testMarkdownPreviewDismissalPreservesPrompt() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip("driven by the disposable scroll integration lane")
        }
        XCUIDevice.shared.orientation = XCUIDevice.shared.supportsPointerInteraction ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SCROLL_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_TOUCH_SCROLL_HARNESS"] = "0"
        app.launchEnvironment["TESSERA_IDLE_REDRAW_HARNESS"] = "preview"
        app.launchEnvironment["TESSERA_PREVIEW_RESIZE_PULSE"] = "1"
        app.launchEnvironment["TESSERA_PREVIEW_MODE"] = "popup"
        app.launch()
        defer { app.terminate() }
        let terminal = app.descendants(matching: .any)["terminal-scroll-harness"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        try waitForValue("preview-clean", on: terminal, timeout: 30)
    }

    func testIdleRedrawAndSplitColorRepaint() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip("driven by the disposable scroll integration lane")
        }
        XCUIDevice.shared.orientation = XCUIDevice.shared.supportsPointerInteraction ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        for (mode, expected) in [("1", "redraw-stable"), ("color", "repaint-clean")] {
            app.launchEnvironment["TESSERA_SCROLL_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_TOUCH_SCROLL_HARNESS"] = "0"
            app.launchEnvironment["TESSERA_IDLE_REDRAW_HARNESS"] = mode
            app.launch()
            let terminal = app.descendants(matching: .any)["terminal-scroll-harness"]
            XCTAssertTrue(terminal.waitForExistence(timeout: 8))
            try waitForValue(expected, on: terminal, timeout: 20)
            app.terminate()
        }
    }

    func testPrimaryScrollMovesIntoHistoryAndBackToBottom() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip(
                "scroll wiring is driven by scripts/integration/run-integration-tests.sh"
            )
        }
        XCTAssertTrue(XCUIDevice.shared.supportsPointerInteraction)
        XCUIDevice.shared.orientation = .landscapeLeft

        let app = XCUIApplication()
        // The runner injects TESSERA_SCROLL_HARNESS into the dedicated
        // simulator's launchd environment. `activate` avoids asking XCTest to
        // wait for terminal rendering to become globally quiescent.
        app.activate()

        let state = app.descendants(matching: .any)["terminal-scroll-harness"]
        XCTAssertTrue(state.waitForExistence(timeout: 8))
        try waitForValue("bottom", on: state, timeout: 5)

        app.scroll(byDeltaX: 0, deltaY: -800)
        try waitForValue("history", on: state, timeout: 5)

        // XCUITest's synthesized positive and negative deltas are not
        // guaranteed to deliver equal UIPan translations. Drive toward the
        // real boundary with a small cap; the production path clamps at the
        // live tail and the accessibility oracle confirms arrival.
        for _ in 0..<3 {
            if state.value as? String == "bottom" { break }
            app.scroll(byDeltaX: 0, deltaY: 800)
        }
        try waitForValue("bottom", on: state, timeout: 5)
    }

    func testHookProvenWorkingAgentConsumesPointerScrollAndShowsNotice() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip(
                "scroll wiring is driven by scripts/integration/run-integration-tests.sh"
            )
        }
        XCTAssertTrue(XCUIDevice.shared.supportsPointerInteraction)
        XCUIDevice.shared.orientation = .landscapeLeft

        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SCROLL_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_SCROLL_BLOCK_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let state = app.descendants(matching: .any)["terminal-scroll-harness"]
        XCTAssertTrue(state.waitForExistence(timeout: 8))
        try waitForValue("bottom", on: state, timeout: 5)

        app.scroll(byDeltaX: 0, deltaY: -800)

        try waitForValue("agent-blocked-bottom", on: state, timeout: 5)
        XCTAssertTrue(
            app.descendants(matching: .any)["agent-scroll-prevention-notice"]
                .waitForExistence(timeout: 2)
        )

        // A horizontal-dominant trackpad gesture can still carry a vertical
        // component. The guard must consume that Y delta as well.
        app.scroll(byDeltaX: 800, deltaY: -200)
        try waitForValue("agent-blocked-bottom", on: state, timeout: 5)
        XCTAssertEqual(
            state.value as? String,
            "agent-blocked-bottom",
            "blocked pointer input must leave primary-screen scrollback at the live tail"
        )
    }

    private func waitForValue(
        _ value: String,
        on element: XCUIElement,
        timeout: TimeInterval
    ) throws {
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(
            result,
            .completed,
            "expected scroll state \(value), got \(String(describing: element.value))"
        )
    }
}

/// Regression for direct-touch scrolling in alternate-screen TUIs such as
/// Claude Code. Unlike `XCUIApplication.scroll`, `swipeUp` synthesizes a
/// touchscreen pan and therefore exercises the phone-only failure path.
final class TerminalTouchScrollHarnessTests: XCTestCase {
    func testTouchSwipeForwardsMouseWheelInAlternateScreen() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_TOUCH_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip(
                "touch scroll wiring is driven by scripts/integration/run-scroll-harness-tests.sh"
            )
        }
        XCUIDevice.shared.orientation = .portrait

        let app = XCUIApplication()
        app.activate()

        let terminal = app.descendants(matching: .any)["terminal-touch-scroll-harness"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        try waitForValue("ready", on: terminal, timeout: 5)

        terminal.swipeUp()
        try waitForValue("mouse-wheel-forwarded", on: terminal, timeout: 5)
    }

    func testHookProvenWorkingAgentConsumesTouchScrollAndShowsNotice() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_TOUCH_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip(
                "touch scroll wiring is driven by scripts/integration/run-scroll-harness-tests.sh"
            )
        }
        XCUIDevice.shared.orientation = .portrait

        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_TOUCH_SCROLL_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_SCROLL_BLOCK_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let terminal = app.descendants(matching: .any)["terminal-touch-scroll-harness"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        try waitForValue("ready", on: terminal, timeout: 5)

        terminal.swipeUp()

        try waitForValue("agent-scroll-blocked", on: terminal, timeout: 5)
        XCTAssertTrue(
            app.descendants(matching: .any)["agent-scroll-prevention-notice"]
                .waitForExistence(timeout: 2)
        )
    }

    /// mosh+tmux primary screen: finger pans reach the host's history hook
    /// the way a trackpad's do.
    func testMoshPrimaryFingerPanRequestsHistory() throws {
        let (_, terminal) = try launchPrimaryHarness(.moshPrimary, blocksAgentScrolling: false)
        terminal.swipeDown()
        try waitForValue("primary-history-requested", on: terminal, timeout: 5)
    }

    /// SSH+tmux primary screen: UIScrollView's own finger pan and its glide
    /// reach the host frame by frame, until a fling's glide carries past the
    /// oldest row. SwiftTerm reports none of them, and without them a finger
    /// never asked the inline history ladder for more than its 2000-row
    /// attach capture.
    func testInlinePrimaryFingerFramesReachTheHostThroughTheGlide() throws {
        let (_, terminal) = try launchPrimaryHarness(.inlinePrimary, blocksAgentScrolling: false)
        for _ in 0..<6 where terminal.value as? String != "native-frames-crossed-oldest" {
            terminal.swipeDown(velocity: .fast)
            sleep(2)
        }
        try waitForValue("native-frames-crossed-oldest", on: terminal, timeout: 5)
    }

    /// The blocker takes vertical-dominant finger pans only. A diagonal one
    /// must not reach UIScrollView's own pan on a primary screen either, where
    /// it would move history and, under SSH+tmux, ask for more.
    func testHookProvenWorkingAgentConsumesDiagonalInlinePrimaryFingerPan() throws {
        let (app, terminal) = try launchPrimaryHarness(.inlinePrimary, blocksAgentScrolling: true)
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.35)).press(
            forDuration: 0.05,
            thenDragTo: terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)),
            withVelocity: XCUIGestureVelocity(600),
            thenHoldForDuration: 0.1
        )
        try waitForValue("agent-scroll-blocked", on: terminal, timeout: 5)
        XCTAssertTrue(
            app.descendants(matching: .any)["agent-scroll-prevention-notice"]
                .waitForExistence(timeout: 2)
        )
        sleep(1)
        XCTAssertEqual(
            terminal.value as? String,
            "agent-scroll-blocked",
            "a diagonal finger pan moved primary history while an agent works"
        )
    }

    /// The blocker takes vertical-dominant finger pans. A diagonal one still
    /// carries a vertical component and must not reach the history hook.
    func testHookProvenWorkingAgentConsumesDiagonalMoshPrimaryFingerPan() throws {
        let (app, terminal) = try launchPrimaryHarness(.moshPrimary, blocksAgentScrolling: true)
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.35)).press(
            forDuration: 0.05,
            thenDragTo: terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)),
            withVelocity: XCUIGestureVelocity(600),
            thenHoldForDuration: 0.1
        )
        try waitForValue("agent-scroll-blocked", on: terminal, timeout: 5)
        XCTAssertTrue(
            app.descendants(matching: .any)["agent-scroll-prevention-notice"]
                .waitForExistence(timeout: 2)
        )
        sleep(1)
        XCTAssertEqual(
            terminal.value as? String,
            "agent-scroll-blocked",
            "a diagonal finger pan moved primary history while an agent works"
        )
    }

    private enum PrimaryHarness: String {
        case moshPrimary = "TESSERA_TOUCH_SCROLL_HARNESS_MOSH_PRIMARY"
        case inlinePrimary = "TESSERA_TOUCH_SCROLL_HARNESS_INLINE_PRIMARY"
    }

    private func launchPrimaryHarness(
        _ harness: PrimaryHarness,
        blocksAgentScrolling: Bool
    ) throws -> (XCUIApplication, XCUIElement) {
        guard ProcessInfo.processInfo.environment["TESSERA_TOUCH_SCROLL_CAPTURE"] == "1" else {
            throw XCTSkip(
                "touch scroll wiring is driven by scripts/integration/run-scroll-harness-tests.sh"
            )
        }
        XCUIDevice.shared.orientation = .portrait

        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_TOUCH_SCROLL_HARNESS"] = "1"
        app.launchEnvironment[harness.rawValue] = "1"
        if blocksAgentScrolling {
            app.launchEnvironment["TESSERA_AGENT_SCROLL_BLOCK_HARNESS"] = "1"
        }
        app.launch()
        addTeardownBlock { app.terminate() }

        let terminal = app.descendants(matching: .any)["terminal-touch-scroll-harness"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        try waitForValue("ready", on: terminal, timeout: 5)
        return (app, terminal)
    }

    private func waitForValue(
        _ value: String,
        on element: XCUIElement,
        timeout: TimeInterval
    ) throws {
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(
            result,
            .completed,
            "expected touch-scroll state \(value), got \(String(describing: element.value))"
        )
    }
}

/// Pin for ordinary XCUITest quiescence under the swipe pad's continuous
/// states. The dictation harness runs the pad's real repeatForever pulse
/// (dot + pill); without `TESSERA_STATIC_RINGS` every public-API tap stalls
/// waiting for app idle until XCTest's ~30 s per-event timeout lapses. The
/// launch environment is the checked-in default automation path — no
/// simulator accessibility mutation (Reduce Motion) required.
final class SwipePadQuiescenceHarnessTests: XCTestCase {
    func testStandardTapsCompleteWithStaticRings() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SWIPEPAD_DICTATION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launch()
        defer { app.terminate() }

        let restart = app.buttons["swipepad-harness-restart"]
        XCTAssertTrue(restart.waitForExistence(timeout: 15))

        // Two ordinary taps (each implicitly waits for app idle). With the
        // rings static these are near-instant; a regressed gate makes each
        // one sit out the full idle timeout, so the wall-clock bound is the
        // actual assertion.
        let started = Date()
        restart.tap()
        restart.tap()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(
            elapsed,
            20,
            "standard taps stalled (\(elapsed)s) — a continuous animation is defeating TESSERA_STATIC_RINGS"
        )

        let outcome = app.staticTexts["swipepad-harness-outcome"]
        XCTAssertTrue(outcome.waitForExistence(timeout: 5))
    }
}

/// Visual pin for the completion treatment: the host-free harness renders the
/// production puck in landscape and retains a screenshot in the test result.
final class SwipePadStatusGlowHarnessTests: XCTestCase {
    func testFinishedStateRendersOnTheWholePuck() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SWIPEPAD_STATUS_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SWIPEPAD_STATUS_HARNESS_STATE"] = "finished"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }

        let puck = app.descendants(matching: .any)["swipepad-puck"]
        XCTAssertTrue(puck.waitForExistence(timeout: 15))
        XCTAssertTrue(puck.label.contains("finished"))

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "swipepad-finished-full-pad-glow"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Device-matrix pin for the unsaved cold-launch position. The production
/// four-petal surface is forced open so a screenshot and accessibility query
/// distinguish the cardinal radial from the edge chip-stack fallback.
final class SwipePadDefaultPlacementHarnessTests: XCTestCase {
    func testDefaultPlacementKeepsRadialInPortrait() throws {
        try runDefaultPlacementCheck(orientation: .portrait)
    }

    func testDefaultPlacementKeepsRadialInLandscape() throws {
        try runDefaultPlacementCheck(orientation: .landscapeLeft)
    }

    private func runDefaultPlacementCheck(
        orientation: UIDeviceOrientation
    ) throws {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SWIPEPAD_OVERFLOW_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SWIPEPAD_USE_DEFAULT_POSITION"] = "1"
        app.launchEnvironment["TESSERA_SWIPEPAD_FORCE_RADIAL_OPEN"] = "1"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        XCUIDevice.shared.orientation = orientation
        app.launch()
        defer { app.terminate() }

        let puck = app.descendants(matching: .any)["swipepad-puck"]
        XCTAssertTrue(puck.waitForExistence(timeout: 15))

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = orientation.isLandscape
            ? "swipepad-default-landscape"
            : "swipepad-default-portrait"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertTrue(
            app.descendants(matching: .any)["swipepad-radial-petal-right"]
                .waitForExistence(timeout: 3),
            "default position fell back to direction rows"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["swipepad-chip-stack"].exists
        )
    }
}

/// R4-F2 interaction closure: overflow stays separately reachable without
/// taking the configured down gesture away from its macro.
final class SwipePadOverflowHarnessTests: XCTestCase {
    func testPuckMoreAndDownMacroRemainIndependentlyReachable() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SWIPEPAD_OVERFLOW_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }

        let puck = app.descendants(matching: .any)["swipepad-puck"]
        XCTAssertTrue(puck.waitForExistence(timeout: 15))

        let outcome = app.staticTexts["swipepad-overflow-outcome"]
        XCTAssertTrue(outcome.waitForExistence(timeout: 5))

        puck.tap()
        expectation(
            for: NSPredicate(format: "label CONTAINS %@", "more 1"),
            evaluatedWith: outcome
        )
        waitForExpectations(timeout: 5)

        let start = puck.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let down = puck.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2.0))
        start.press(forDuration: 0.08, thenDragTo: down)
        let sent = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "sent 35 0d"),
            object: outcome
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [sent], timeout: 5),
            .completed,
            "the down swipe must send its macro: \(outcome.label)"
        )
    }
}

/// Regression coverage for the browse-page sidebar toggle in both iPad
/// orientations. The shell once stored `NavigationSplitViewVisibility` and
/// derived visibility from `!= .detailOnly`; on iPadOS 26 `.automatic`
/// compares equal to `.detailOnly` in portrait, so the floating reveal
/// button existed but assigning `.automatic` was a no-op. The launch
/// arguments below pre-complete first-open flows so the landing page is
/// interactive rather than covered by the Nearby Setup modal.
final class SidebarToggleHarnessTests: XCTestCase {
    func testSidebarToggleWorksInPortrait() throws {
        try runToggleCheck(orientation: .portrait)
    }

    func testSidebarToggleWorksInLandscape() throws {
        try runToggleCheck(orientation: .landscapeLeft)
    }

    private func runToggleCheck(orientation: UIDeviceOrientation) throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("the floating sidebar toggle is an iPad affordance")
        }
        XCUIDevice.shared.orientation = orientation

        let app = XCUIApplication()
        app.launchArguments += [
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
        ] + skipsWhatsNewArguments
        app.launch()
        defer { app.terminate() }

        let collapse = app.descendants(matching: .any)["Hide Sidebar"].firstMatch
        let reveal = app.descendants(matching: .any)["Show Sidebar"].firstMatch

        // The sidebar starts expanded on every orientation.
        XCTAssertTrue(
            collapse.waitForExistence(timeout: 10),
            "sidebar collapse chevron missing after launch"
        )

        collapse.tap()
        XCTAssertTrue(
            reveal.waitForExistence(timeout: 5),
            "floating reveal button missing after collapsing the sidebar"
        )

        reveal.tap()
        XCTAssertTrue(
            collapse.waitForExistence(timeout: 5),
            "sidebar did not reopen after tapping the reveal button"
        )
    }
}

/// The production rail toolbar over stub actions (`TESSERA_DUO_RAIL_HARNESS`).
/// Rail glyphs are monochrome: the back chevron, the actions and a lit toggle
/// never take the accent.
final class DuoRailToolbarHarnessTests: XCTestCase {
    func testRailGlyphsNeverTakeTheAccent() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone, !isIPhoneDuoSimulator else {
            throw XCTSkip("the check reads a phone's bottom tab bar")
        }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_DUO_RAIL_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_DUO_RAIL_HARNESS_OPEN"] = "find"
        app.launch()
        defer { app.terminate() }

        let back = app.buttons["duo-rail-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        RunLoop.current.run(until: Date().addingTimeInterval(1))

        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "rail-toolbar"
        attachment.lifetime = .keepAlways
        add(attachment)
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.height) / app.frame.height
        let bar = (back.frame.minY - 4) * scale..<(back.frame.maxY + 4) * scale
        // The lit find toggle alone fills a glyph-sized disc; the harness label
        // across the bar accounts for about 1,400.
        let glyphs = Self.pixels(in: image, rows: bar) { r, g, b in min(r, g, b) > 200 }
        let accent = Self.pixels(in: image, rows: bar) { r, g, b in b >= 180 && b - r >= 80 && b - g >= 30 }
        XCTAssertGreaterThan(glyphs, 6_000, "the capture must show the rail's glyphs")
        XCTAssertEqual(accent, 0, "a rail glyph took the accent")
    }

    /// Pixels in `rows` (pixel rows) whose colour `matches`.
    private static func pixels(in image: CGImage, rows: Range<CGFloat>, matching matches: (Int, Int, Int) -> Bool) -> Int {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return -1 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let first = max(0, Int(rows.lowerBound)), last = min(height, Int(rows.upperBound))
        guard first < last else { return 0 }
        var count = 0
        for y in first..<last {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if matches(Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2])) { count += 1 }
            }
        }
        return count
    }
}

/// Production responder-path acceptance for the iPhone keyboard control.
///
/// The harness is host-free and uses the real TerminalSurfaceBound plus the
/// real SessionAccessoryBar. The accessory-bar button must restore first
/// responder after dismissal and show the keyboard again.
final class IPhoneKeyboardHarnessTests: XCTestCase {
    func testKeyboardButtonTogglesDismissalAndRestoration() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("iPhone keyboard harness requires an iPhone simulator")
        }

        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let terminal = app.descendants(matching: .any)["iphone-keyboard-terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))
        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        try waitForValue("visible", on: state, timeout: 8)
        let viewportRows = app.descendants(matching: .any)[
            "iphone-terminal-viewport-rows"
        ]
        XCTAssertTrue(viewportRows.waitForExistence(timeout: 5))
        let keyboardVisibleRows = try waitForRows(
            on: viewportRows,
            timeout: 8,
            where: { $0 > 0 },
            description: "become positive"
        )

        let hideCount = app.descendants(matching: .any)[
            "iphone-keyboard-hide-count"
        ]
        XCTAssertTrue(hideCount.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: hideCount.value ?? ""), "0")
        let orientationNoise = app.buttons[
            "iphone-keyboard-orientation-noise"
        ]
        XCTAssertTrue(orientationNoise.waitForExistence(timeout: 5))
        XCTAssertTrue(orientationNoise.isHittable)
        orientationNoise.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(
            String(describing: hideCount.value ?? ""),
            "0",
            "physical orientation noise must not dismiss the software keyboard"
        )
        XCTAssertEqual(String(describing: state.value ?? ""), "visible")
        XCTAssertEqual(
            String(describing: viewportRows.value ?? ""),
            String(keyboardVisibleRows),
            "physical orientation noise must not change the terminal viewport"
        )

        let hide = app.buttons["Hide Keyboard"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        let leftArrow = app.descendants(matching: .any)["Left Arrow"]
        XCTAssertTrue(leftArrow.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(
            leftArrow.frame.maxX,
            hide.frame.minX,
            "the iPhone keyboard-dismiss control must not cover the last fully visible navigation key"
        )
        XCTAssertTrue(hide.isHittable)
        hide.tap()
        try waitForValue("hidden", on: state, timeout: 8)
        _ = try waitForRows(
            on: viewportRows,
            timeout: 8,
            where: { $0 == keyboardVisibleRows },
            description: "remain stable after hiding the keyboard"
        )

        let show = app.buttons["Show Keyboard"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertTrue(show.isHittable)
        let escape = app.descendants(matching: .any)["Escape"]
        XCTAssertTrue(escape.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(
            escape.frame.minX,
            app.frame.minX + 12,
            "the collapsed bar must clear the iPhone's leading display curve"
        )
        XCTAssertLessThanOrEqual(
            show.frame.maxX,
            app.frame.maxX - 12,
            "the collapsed bar must clear the iPhone's trailing display curve"
        )
        show.tap()
        try waitForValue("visible", on: state, timeout: 8)
        _ = try waitForRows(
            on: viewportRows,
            timeout: 8,
            where: { $0 == keyboardVisibleRows },
            description: "return after showing the keyboard"
        )
        XCTAssertTrue(app.buttons["Hide Keyboard"].waitForExistence(timeout: 5))
    }

    /// RT-03: a real interface rotation keeps the keyboard with the terminal,
    /// both ways. The orientation noise above never rotates the window, and
    /// a rotation that resigned the terminal left it waiting for a SwiftUI
    /// update that a rotation does not send.
    func testRealRotationKeepsTheKeyboardWithTheTerminal() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("iPhone keyboard harness requires an iPhone simulator")
        }

        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        // `[Tessera][KeyboardDiag]` lines in the simulator log name each
        // focus and keyboard event, for a failure here.
        app.launchArguments += ["-Diagnostics.VerboseEnabled", "YES"]
        app.launch()
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }

        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        try waitForValue("visible", on: state, timeout: 8)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        attachScreen("rotation-start")
        // The bar rides the keyboard UIKit reports, so its toggle keeps one
        // distance above that keyboard's top in every orientation. Not the
        // drawn keys: after a rotation iOS's one-time slide-to-type card draws
        // taller than the keyboard it reports.
        let gap = try barGapAboveKeyboard(app)
        XCTAssertGreaterThanOrEqual(gap, 0, "the bar must start above the keyboard")

        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            let window = app.windows.firstMatch
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline,
                  (window.frame.width > window.frame.height) != orientation.isLandscape {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            XCTAssertEqual(
                window.frame.width > window.frame.height, orientation.isLandscape,
                "the window did not rotate to \(orientation.rawValue)"
            )
            // Past the rotation's own keyboard animation, so a hide that
            // nothing reclaims has had time to land.
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            attachScreen("rotation-\(orientation.rawValue)")
            XCTAssertEqual(
                String(describing: state.value ?? ""), "visible",
                "the keyboard must stay up after rotating to \(orientation.rawValue)"
            )
            XCTAssertTrue(app.buttons["Hide Keyboard"].exists)
            XCTAssertFalse(app.buttons["Show Keyboard"].exists)
            XCTAssertEqual(
                try barGapAboveKeyboard(app), gap, accuracy: 1,
                "the bar must stay on the keyboard after rotating to \(orientation.rawValue)"
            )
        }
    }

    /// Points between the bar's keyboard toggle and the reported keyboard top.
    private func barGapAboveKeyboard(_ app: XCUIApplication) throws -> CGFloat {
        let top = app.descendants(matching: .any)["iphone-keyboard-top"]
        XCTAssertTrue(top.waitForExistence(timeout: 5))
        let value = String(describing: top.value ?? "")
        let keyboardTop = try XCTUnwrap(Double(value), "no reported keyboard top: \(value)")
        let toggle = app.buttons["Hide Keyboard"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        return CGFloat(keyboardTop) - toggle.frame.maxY
    }

    /// N-05: the lifted terminal draws nothing above where it rests. A fed
    /// prompt walks to the last row, so the whole layer rides the keyboard's
    /// lift and its rows would reach the status bar's band beside the
    /// Dynamic Island. The band must stay dark; the rows below it must not,
    /// or the capture missed the terminal and the band proves nothing.
    func testLiftedTerminalDrawsNothingAboveItsRestingTop() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("iPhone keyboard harness requires an iPhone simulator")
        }

        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_KEYBOARD_HARNESS_FEED"] = "1"
        app.launch()
        defer { app.terminate() }

        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        try waitForValue("visible", on: state, timeout: 8)
        // Outside the keyboard layout, so it marks the session's resting top.
        let restingTop = app.buttons["iphone-keyboard-orientation-noise"]
        XCTAssertTrue(restingTop.waitForExistence(timeout: 5))
        let top = restingTop.frame.minY
        // A phone without a notch or island, its status bar hidden, has no
        // band above the terminal to overdraw.
        guard top > 20 else { throw XCTSkip("no band above the terminal on this device") }

        // One line every 0.4 s fills the visible rows within ~16 s.
        RunLoop.current.run(until: Date().addingTimeInterval(20))
        XCTAssertEqual(String(describing: state.value ?? ""), "visible")

        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "lifted-terminal"
        attachment.lifetime = .keepAlways
        add(attachment)
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.height) / app.frame.height
        let band = Self.litPixels(in: image, rows: 2 * scale..<(top - 2) * scale)
        let rows = Self.litPixels(in: image, rows: (top + 40) * scale..<(top + 240) * scale)
        XCTAssertGreaterThan(rows, 200, "the capture must show the terminal's rows")
        XCTAssertEqual(band, 0, "lifted rows drew above the terminal's resting top")
    }

    /// Pixels brighter than the dark harness background in a band of rows.
    private func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func litPixels(in image: CGImage, rows: Range<CGFloat>) -> Int {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return -1 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let first = max(0, Int(rows.lowerBound)), last = min(height, Int(rows.upperBound))
        guard first < last else { return 0 }
        var lit = 0
        for y in first..<last {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if max(pixels[i], pixels[i + 1], pixels[i + 2]) > 96 { lit += 1 }
            }
        }
        return lit
    }

    func testOptInResizeChangesViewportRows() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("iPhone keyboard harness requires an iPhone simulator")
        }

        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_KEYBOARD_RESIZE_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        try waitForValue("visible", on: state, timeout: 8)
        let viewportRows = app.descendants(matching: .any)[
            "iphone-terminal-viewport-rows"
        ]
        XCTAssertTrue(viewportRows.waitForExistence(timeout: 5))
        let keyboardVisibleRows = try waitForRows(
            on: viewportRows,
            timeout: 8,
            where: { $0 > 0 },
            description: "become positive"
        )

        let hide = app.buttons["Hide Keyboard"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        hide.tap()
        try waitForValue("hidden", on: state, timeout: 8)
        _ = try waitForRows(
            on: viewportRows,
            timeout: 8,
            where: { $0 > keyboardVisibleRows },
            description: "increase after opting into keyboard resize"
        )
    }

    private func waitForValue(
        _ value: String,
        on element: XCUIElement,
        timeout: TimeInterval
    ) throws {
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: timeout),
            .completed,
            "expected keyboard state \(value), got \(String(describing: element.value))"
        )
    }

    private func waitForRows(
        on element: XCUIElement,
        timeout: TimeInterval,
        where predicate: (Int) -> Bool,
        description: String
    ) throws -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let value = String(describing: element.value ?? "")
            if let rows = Int(value), predicate(rows) {
                return rows
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline

        XCTFail(
            "Expected viewport rows to \(description); final value was \(String(describing: element.value ?? ""))"
        )
        throw NSError(
            domain: "IPhoneKeyboardHarnessTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Viewport row expectation failed"]
        )
    }
}

/// The session's keyboard translation deliberately pushes the composed surface
/// up behind the software keyboard so SwiftTerm's grid never reflows. Find is
/// the one thing that trade-off cannot cover: the query field and match counter
/// are an input the user has to *read* while typing into it, and before
/// `KeyboardLiftExemptChrome` they rode the translation ~336 pt above the top of
/// the screen.
///
/// Frames, not existence: the field stayed hittable off-screen the whole time,
/// which is exactly why this went unnoticed.
final class IPhoneFindBarKeyboardHarnessTests: XCTestCase {
    func testFindFieldStaysOnScreenWithTheSoftwareKeyboardUp() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("software-keyboard find acceptance requires an iPhone simulator")
        }

        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        let visible = NSPredicate(format: "value == %@", "visible")
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: visible, object: state)],
                timeout: 8
            ),
            .completed,
            "the harness terminal must have raised the software keyboard"
        )

        let viewportRows = app.descendants(matching: .any)[
            "iphone-terminal-viewport-rows"
        ]
        XCTAssertTrue(viewportRows.waitForExistence(timeout: 5))

        let openFind = app.buttons["iphone-keyboard-open-find"]
        XCTAssertTrue(openFind.waitForExistence(timeout: 5))
        openFind.tap()

        let field = app.textFields["find-query-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // Focus (and therefore the keyboard) belongs to the find field now.
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: visible, object: state)],
                timeout: 8
            ),
            .completed
        )
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        let screen = app.frame
        let frame = field.frame
        XCTAssertGreaterThanOrEqual(
            frame.minY,
            screen.minY,
            "the find query field must not sit above the top of the screen"
        )
        XCTAssertLessThanOrEqual(
            frame.maxY,
            keyboard.frame.minY,
            "the find query field must not sit under the software keyboard"
        )

        // The translation still has to be doing its job: a grid that reflowed to
        // fit above the keyboard would report roughly the 18–24 rows the phone
        // viewport holds, not the retained window-bottom height.
        let rows = Int(String(describing: viewportRows.value ?? "")) ?? 0
        XCTAssertGreaterThan(
            rows,
            26,
            "pinning the chrome must not reintroduce a keyboard-driven grid reflow"
        )

        // Reachable, not merely on screen: an element whose centre falls outside
        // the window is not hittable, which is the other half of the regression.
        // Focus is deliberately not asserted here — the harness terminal mounts
        // with the reclaim policy of an unfocused pane surface, not a live
        // session's, so who holds first responder is not a faithful signal.
        XCTAssertTrue(
            field.isHittable,
            "the find query field must be reachable where it renders"
        )
    }
}

/// Rendering acceptance for the accessory bar against the real software
/// keyboard. Unlike existence/hittability checks, this compares the rendered
/// frames so the keyboard cannot cover even a still-accessible portion of a
/// chip or the keyboard toggle.
final class KeyboardAccessoryOcclusionHarnessTests: XCTestCase {
    func testAccessoryBarClearsKeyboardInPortrait() throws {
        try assertAccessoryBarClearsKeyboard(orientation: .portrait)
    }

    func testAccessoryBarClearsKeyboardInLandscape() throws {
        try assertAccessoryBarClearsKeyboard(orientation: .landscapeLeft)
    }

    private func assertAccessoryBarClearsKeyboard(
        orientation: UIDeviceOrientation
    ) throws {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        let visible = NSPredicate(format: "value == %@", "visible")
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: visible, object: state)],
                timeout: 8
            ),
            .completed
        )

        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        let escape = app.descendants(matching: .any)["Escape"]
        XCTAssertTrue(escape.waitForExistence(timeout: 5))
        let toggleLabel = UIDevice.current.userInterfaceIdiom == .phone
            ? "Hide Keyboard"
            : "Hide Accessory Bar"
        let toggle = app.buttons[toggleLabel]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))

        let keyboardTop = keyboard.frame.minY
        for element in [escape, toggle] {
            XCTAssertLessThanOrEqual(
                element.frame.maxY,
                keyboardTop + 1,
                "\(element.label) must remain fully above the software keyboard"
            )
            XCTAssertTrue(
                element.isHittable,
                "\(element.label) must remain tappable above the software keyboard"
            )
        }
    }
}

/// The collapsed iPhone bar is intentionally translated instead of inserted
/// into layout: its controls must clear the Home-indicator gesture region
/// without changing SwiftTerm's viewport rows.
final class IPhoneCollapsedAccessorySafeAreaHarnessTests: XCTestCase {
    func testCollapsedAccessoryBarClearsSystemGestureRegionInPortrait() throws {
        try assertCollapsedAccessoryBarClearsSystemGestureRegion(
            orientation: .portrait
        )
    }

    func testCollapsedAccessoryBarClearsSystemGestureRegionInLandscape() throws {
        try assertCollapsedAccessoryBarClearsSystemGestureRegion(
            orientation: .landscapeLeft
        )
    }

    private func assertCollapsedAccessoryBarClearsSystemGestureRegion(
        orientation: UIDeviceOrientation
    ) throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("collapsed accessory safe-area acceptance requires an iPhone simulator")
        }

        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_KEYBOARD_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        let state = app.descendants(matching: .any)["iphone-keyboard-state"]
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        let hide = app.buttons["Hide Keyboard"]
        XCTAssertTrue(hide.waitForExistence(timeout: 8))
        hide.tap()

        let hidden = NSPredicate(format: "value == %@", "hidden")
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: hidden, object: state)],
                timeout: 8
            ),
            .completed
        )

        let show = app.buttons["Show Keyboard"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertTrue(show.isHittable)
        let clearance = app.frame.maxY - show.frame.maxY
        XCTAssertGreaterThanOrEqual(
            clearance,
            20,
            "collapsed accessory controls must clear the Home-indicator safe area"
        )
    }
}

final class IPhoneCompanionHarnessTests: XCTestCase {
    func testIntegrationRepairIsPresentedByExactSessionChrome() throws {
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .phone
            ? .portrait
            : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS_MODE"] =
            UIDevice.current.userInterfaceIdiom == .phone ? "integration" : "integration-popover"
        // Idle waits must not stretch into the presentation delay.
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        // The chrome starts its delay no earlier than this, so the warning can
        // appear no earlier than `launched` + the delay. Absence is asserted
        // only while that is still provably true.
        let delay = 5.0 // Core: AgentIntegrationCheckPolicy.warningPresentationDelayMilliseconds
        let launched = Date()
        app.launch()
        defer { app.terminate() }
        func withinDelay() -> Bool { Date().timeIntervalSince(launched) < delay - 1 }

        if UIDevice.current.userInterfaceIdiom == .phone {
            // The phone bar has no warning control: the status dot carries it,
            // and only after the warning has held for the presentation delay.
            let switcher = app.buttons["compact-session-switcher"]
            XCTAssertTrue(switcher.waitForExistence(timeout: 10))
            let early = XCUIScreen.main.screenshot()
            let earlyLabel = switcher.label
            if withinDelay() {
                XCTAssertFalse(earlyLabel.contains("Agent integration inactive here"),
                               "the warning must wait out the presentation delay")
                if let early = Self.attentionRingPixels(around: switcher.frame, in: early) {
                    XCTAssertLessThan(early, 20, "no ring before the delay")
                }
            }
            expectation(
                for: NSPredicate(format: "label CONTAINS %@", "Agent integration inactive here"),
                evaluatedWith: switcher
            )
            waitForExpectations(timeout: 15)
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(launched), delay)
            XCTAssertFalse(app.buttons["agent-integration-warning"].exists)
            // The dot keeps its connection colour and gains an amber ring.
            let ring = try XCTUnwrap(
                Self.attentionRingPixels(around: switcher.frame, in: XCUIScreen.main.screenshot()),
                "the connected (green) status dot must still be visible"
            )
            XCTAssertGreaterThan(ring, 100, "the status dot must carry the warning ring")
            switcher.tap()
        } else {
            if withinDelay() {
                XCTAssertFalse(app.buttons["agent-integration-warning"].exists,
                               "the warning must wait out the presentation delay")
            }
            XCTAssertTrue(app.buttons["agent-integration-warning"].waitForExistence(timeout: 15))
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(launched), delay)
        }
        XCTAssertTrue(app.staticTexts["Agent integration inactive here"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Enable in This Shell"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["agent-center-v2-integration-status"].exists)
    }

    /// Amber pixels in the ring's annulus around the green status dot at the
    /// leading edge of `frame`, or nil when no green dot is visible there.
    private static func attentionRingPixels(around frame: CGRect, in screenshot: XCUIScreenshot) -> Int? {
        let image = screenshot.image
        guard let cgImage = image.cgImage, image.size.width > 0 else { return nil }
        let scale = CGFloat(cgImage.width) / image.size.width
        let region = CGRect(x: (frame.minX - 8) * scale, y: frame.minY * scale,
                            width: 48 * scale, height: frame.height * scale)
            .integral
            .intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard !region.isEmpty, let crop = cgImage.cropping(to: region) else { return nil }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * width + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
        }
        var greenX = 0, greenY = 0, green = 0
        for y in 0..<height { for x in 0..<width {
            let (r, g, b) = rgb(x, y)
            if g > 150, r < 130, b < 150 { greenX += x; greenY += y; green += 1 }
        } }
        guard green > 20 else { return nil }
        let centerX = Double(greenX) / Double(green), centerY = Double(greenY) / Double(green)
        // The dot is 7pt across and the steady ring 13pt; count between them.
        let inner = 4.5 * Double(scale), outer = 8 * Double(scale)
        var amber = 0
        for y in 0..<height { for x in 0..<width {
            let distance = ((Double(x) - centerX) * (Double(x) - centerX) + (Double(y) - centerY) * (Double(y) - centerY)).squareRoot()
            guard distance >= inner, distance <= outer else { continue }
            let (r, g, b) = rgb(x, y)
            if r > 150, g > 80, b < 90, r - b > 100 { amber += 1 }
        } }
        return amber
    }

    func testContinuityPopoverKeepsTerminalBarVisibleAndRunsBothActions() throws {
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .phone
            ? .portrait
            : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS_MODE"] = "continuity"
        app.launch()
        defer { app.terminate() }

        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let continuity = app.buttons["session-more"]
        let trailingControl = UIDevice.current.userInterfaceIdiom == .phone
            ? app.buttons["session-files"]
            : app.buttons["session-tmux-switcher"]
        XCTAssertTrue(continuity.waitForExistence(timeout: 10))
        XCTAssertTrue(trailingControl.waitForExistence(timeout: 10))
        XCTAssertTrue(continuity.isHittable)
        XCTAssertTrue(trailingControl.isHittable)
        XCTAssertFalse(
            continuity.frame.intersects(trailingControl.frame),
            "continuity and the trailing session control need distinct hit targets"
        )
        let continuityFrame = continuity.frame
        let trailingFrame = trailingControl.frame

        continuity.tap()
        let row = app.buttons[phone ? "session-more-continue" : "session-continuity-menu"]
        XCTAssertTrue(row.waitForExistence(timeout: 5)); row.tap()
        let continueAction = app.buttons["session-continuity-continue"]
        let setUpAction = app.buttons["session-continuity-setup"]
        XCTAssertTrue(continueAction.waitForExistence(timeout: 5))
        XCTAssertTrue(setUpAction.exists)
        XCTAssertTrue(continuity.exists, "the popover must retain its bar anchor")
        XCTAssertTrue(trailingControl.exists, "opening continuity must not hide the terminal bar")
        XCTAssertEqual(continuity.frame, continuityFrame)
        XCTAssertEqual(trailingControl.frame, trailingFrame)

        let result = app.staticTexts["continuity-action-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        continueAction.tap()
        expectation(
            for: NSPredicate(format: "value == %@", "continue"),
            evaluatedWith: result
        )
        waitForExpectations(timeout: 5)

        continuity.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5)); row.tap()
        XCTAssertTrue(setUpAction.waitForExistence(timeout: 5))
        setUpAction.tap()
        expectation(
            for: NSPredicate(format: "value == %@", "set-up"),
            evaluatedWith: result
        )
        waitForExpectations(timeout: 5)
    }

    func testTmuxWindowLongPressOffersSwitchRenameAndCloseActions() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS_MODE"] = "palette"
        app.launch()
        defer { app.terminate() }

        let window = app.descendants(matching: .any)["tmux-window-@1"]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        pressForMenu(window, showing: app.buttons["Switch To"])

        XCTAssertTrue(app.buttons["Switch To"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Rename"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Close Window"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Close Pane"].exists)

        app.buttons["Rename"].tap()
        XCTAssertTrue(app.alerts["Rename tmux Window"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["Window name"].exists)
        app.buttons["Cancel"].tap()
    }

    func testTmuxPaneLongPressOffersSwitchSplitAndCloseActions() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS_MODE"] = "palette"
        app.launch()
        defer { app.terminate() }

        let pane = app.descendants(matching: .any)["tmux-pane-%20"]
        XCTAssertTrue(pane.waitForExistence(timeout: 10))
        pressForMenu(pane, showing: app.buttons["Switch To"])

        XCTAssertTrue(app.buttons["Switch To"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Split Left / Right"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Split Top / Bottom"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Close Pane"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Close Window"].exists)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(app.buttons["Close Pane"].exists)
        XCTAssertFalse(app.buttons["Close Window"].exists)
    }

    /// A loaded simulator can starve the main thread mid-press, so the
    /// release lands before the context menu presents and UIKit cancels it,
    /// as it would for a real press released that early. Press again only
    /// while the element is still uncovered; a menu that never appears still
    /// fails every attempt.
    private func pressForMenu(_ element: XCUIElement, showing marker: XCUIElement) {
        for _ in 0..<3 {
            element.press(forDuration: 1.5)
            if marker.waitForExistence(timeout: 8) || !element.isHittable { return }
        }
    }
}

final class SessionMoreMenuHarnessTests: XCTestCase {
    func testOpenMoreStaysStableDuringTmuxRenamesAndUpdatesInPlace() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let orientation: UIDeviceOrientation = isPad ? .landscapeLeft : .portrait
        XCUIDevice.shared.orientation = orientation

        let trigger = "com.bambouville.tessera.qa.more-rename.\(UUID().uuidString)"
        let notifyOK = UInt32(NOTIFY_STATUS_OK)
        let applied = DispatchSemaphore(value: 0)
        var appliedToken: Int32 = 0
        let registered = notify_register_dispatch(trigger + ".applied", &appliedToken, .global()) { _ in
            applied.signal()
        }
        XCTAssertEqual(registered, notifyOK)
        defer { notify_cancel(appliedToken) }

        let app = XCUIApplication()
        app.launchArguments += skipsWhatsNewArguments + ["-tessera.pref.mode", "light"]
        app.launchEnvironment["TESSERA_TMUX_WINDOW_LIST_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_TMUX_MORE_RENAME_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_TMUX_MORE_RENAME_TRIGGER"] = trigger
        app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = "liquidGlass"
        app.launch()
        defer { app.terminate() }

        let more = app.buttons["session-more"]
        XCTAssertTrue(more.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["tmux-more-ready"].waitForExistence(timeout: 8),
                      "Wait for the fixture windows and notification listeners")
        let screen = try fullScreenBounds(for: app, landscape: isPad)
        let isCompact = app.descendants(matching: .any)["session-phone-bar"].firstMatch.exists
        var renamedTab: CGRect?
        if isPad {
            XCTAssertGreaterThan(screen.width, screen.height)
            let input = app.textFields["tmux-more-keyboard-input"]
            XCTAssertTrue(input.exists)
            input.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            if !isCompact {
                let tab = app.descendants(matching: .any)["tmux-window-2-tab"].firstMatch
                XCTAssertTrue(tab.exists)
                renamedTab = tab.frame.insetBy(dx: 4, dy: 4)
            }
        }

        more.tap()
        let lastRow = app.buttons[isCompact ? "session-more-disconnect" : "session-home"]
        let tunnel = app.buttons[isCompact ? "session-more-tunnels" : "session-forwarding-button"]
        XCTAssertTrue(lastRow.waitForExistence(timeout: 5))
        XCTAssertFalse(tunnel.exists)
        let lastFrame = lastRow.frame
        let firstRow: XCUIElement
        if !isCompact {
            // The bar also has a 44pt Connection Status button.
            let status = NSPredicate(format: "identifier == %@ OR label == %@", "session-more-status", "Connection Status")
            firstRow = try XCTUnwrap(app.buttons.matching(status)
                .allElementsBoundByIndex.first { abs($0.frame.minX - lastFrame.minX) < 2 })
        } else {
            firstRow = app.buttons["session-more-new"]
        }
        XCTAssertTrue(firstRow.isHittable)
        let panel = firstRow.frame.union(lastFrame).insetBy(dx: 12, dy: 4)
        XCTAssertTrue(screen.contains(panel) && panel.width > 80 && panel.height > 40)

        let (baseline, stableMenu) = try settledMenu(
            in: panel, screen: screen, orientation: orientation
        )
        let baselineImage = try XCTUnwrap(baseline.image.cgImage)
        let stableTab = try renamedTab.map {
            try luminance(in: $0, of: baselineImage, screen: screen, orientation: orientation)
        }
        let ink = stableMenu.indices.filter { stableMenu[$0] <= 105 }
        let glass = stableMenu.indices.filter { stableMenu[$0] >= 239 }
        XCTAssertGreaterThan(ink.count, stableMenu.count / 100, "The baseline must contain the menu labels")
        XCTAssertGreaterThan(glass.count, stableMenu.count / 4, "The baseline must contain the light menu fill")

        let uptime = ProcessInfo.processInfo
        var peakTabDelta = 0.0
        var peakExcursion = 0.0
        var worstFrame = baseline
        func capture() -> Capture {
            let started = uptime.systemUptime
            let screenshot = XCUIScreen.main.screenshot()
            return Capture(screenshot: screenshot, started: started, ended: uptime.systemUptime)
        }
        func inkShift(_ frame: Capture) throws -> Double {
            let image = try XCTUnwrap(frame.screenshot.image.cgImage)
            let menu = try luminance(in: panel, of: image, screen: screen, orientation: orientation)
            return meanShift(at: ink, from: stableMenu, to: menu) - meanShift(at: glass, from: stableMenu, to: menu)
        }

        for rename in 1...3 {
            // Start the capture series before triggering. Keep AX queries and
            // bitmap processing out of the timed capture loop.
            let before = capture()
            XCTAssertEqual(notify_post(trigger + ".rename"), notifyOK)
            XCTAssertEqual(applied.wait(timeout: .now() + 5), .success, "Fixture did not apply rename \(rename)")
            var timestamp: UInt64 = 0
            XCTAssertEqual(notify_get_state(appliedToken, &timestamp), notifyOK)
            let renamedAt = TimeInterval(bitPattern: timestamp)
            XCTAssertTrue(renamedAt >= before.ended && renamedAt <= uptime.systemUptime)

            // The old pulse exceeds the budget across this inner part of the
            // 50–300 ms window. Bracket the actual capture, not just the return.
            Thread.sleep(forTimeInterval: max(0, renamedAt + 0.06 - uptime.systemUptime))
            var pulseFrames: [Capture] = []
            while uptime.systemUptime < renamedAt + 0.30 {
                pulseFrames.append(capture())
            }
            XCTAssertTrue(pulseFrames.contains {
                $0.started >= renamedAt + 0.06 && $0.ended <= renamedAt + 0.25
            }, "Rename \(rename) needs a capture wholly inside 60–250 ms. Capture brackets: \(pulseFrames.map { [$0.started - renamedAt, $0.ended - renamedAt] })")

            Thread.sleep(forTimeInterval: max(0, renamedAt + 0.75 - uptime.systemUptime))
            let tail = capture()
            let beforeShift = try inkShift(before)
            let settledShift = try inkShift(tail)
            for frame in pulseFrames {
                let shift = try inkShift(frame)
                let excursion = max(shift - max(beforeShift, settledShift), min(beforeShift, settledShift) - shift)
                if excursion > peakExcursion {
                    peakExcursion = excursion
                    worstFrame = frame.screenshot
                }
                if let renamedTab, let stableTab {
                    let image = try XCTUnwrap(frame.screenshot.image.cgImage)
                    let tab = try luminance(in: renamedTab, of: image, screen: screen, orientation: orientation)
                    peakTabDelta = max(peakTabDelta, changedFraction(from: stableTab, to: tab, above: 16))
                }
            }
        }

        for (name, frame) in [("More before rename", baseline), ("More peak delta", worstFrame)] {
            let attachment = XCTAttachment(screenshot: frame)
            attachment.name = name
            add(attachment)
        }
        if renamedTab != nil {
            XCTAssertGreaterThan(peakTabDelta, 0.02, "The inactive tab must visibly rename during the burst")
        }
        XCTAssertLessThanOrEqual(peakExcursion, 8, "Transient menu ink shift: \(peakExcursion)/255")

        XCTAssertEqual(notify_post(trigger + ".tunnel"), notifyOK)
        XCTAssertTrue(tunnel.waitForExistence(timeout: 8), "The presented menu must pick up the new row")
        XCTAssertTrue(lastRow.exists && tunnel.isHittable)
        tunnel.tap()
        XCTAssertTrue(app.staticTexts["18472"].waitForExistence(timeout: 5),
                      "The new row must open forwarding details for the fixture rule")
    }

    private struct Capture {
        let screenshot: XCUIScreenshot
        let started: TimeInterval
        let ended: TimeInterval
    }

    private func fullScreenBounds(for app: XCUIApplication, landscape: Bool) throws -> CGRect {
        let capture = XCUIScreen.main.screenshot().image
        let image = try XCTUnwrap(capture.cgImage)
        let shortSide = CGFloat(min(image.width, image.height))
        let longSide = CGFloat(max(image.width, image.height))
        let pixels = CGSize(width: landscape ? longSide : shortSide, height: landscape ? shortSide : longSide)
        let appFrame = app.frame
        var screen = CGRect(x: 0, y: 0, width: pixels.width / capture.scale, height: pixels.height / capture.scale)
        var scale = capture.scale
        var springBoardFrame: CGRect?

        func coversDisplay(_ bounds: CGRect, at pixelScale: CGFloat) -> Bool {
            [appFrame.minX - bounds.minX, appFrame.minY - bounds.minY,
             appFrame.maxX - bounds.maxX, appFrame.maxY - bounds.maxY].allSatisfy { abs($0) <= 1 / pixelScale }
        }

        // A raster can arrive with a unit UIImage scale on a Retina display.
        // SpringBoard reports the device's point bounds in the same AX space as the app.
        if !coversDisplay(screen, at: scale) {
            let frame = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame
            springBoardFrame = frame
            if !frame.isEmpty, !frame.isInfinite {
                let shortSide = min(frame.width, frame.height)
                let longSide = max(frame.width, frame.height)
                let size = CGSize(width: landscape ? longSide : shortSide, height: landscape ? shortSide : longSide)
                let xScale = pixels.width / size.width
                let yScale = pixels.height / size.height
                if abs(xScale - yScale) <= 0.01 {
                    screen = CGRect(origin: .zero, size: size)
                    scale = xScale
                }
            }
        }

        try XCTSkipUnless(coversDisplay(screen, at: scale),
                         "More pixel probe requires a full-screen app window. App \(appFrame) pt, display \(screen) pt, "
                         + "screenshot \(image.width)×\(image.height) px, UIImage scale \(capture.scale), "
                         + "measured pixel scale \(scale), "
                         + "SpringBoard \(springBoardFrame.map { String(describing: $0) } ?? "not queried").")
        return screen
    }

    private func settledMenu(in panel: CGRect, screen: CGRect,
                             orientation: UIDeviceOrientation) throws -> (XCUIScreenshot, [UInt8]) {
        let uptime = ProcessInfo.processInfo
        Thread.sleep(forTimeInterval: 0.65)
        let deadline = uptime.systemUptime + 5
        var previous: [UInt8]?
        while uptime.systemUptime < deadline {
            let frame = XCUIScreen.main.screenshot()
            let image = try XCTUnwrap(frame.image.cgImage)
            let current = try luminance(in: panel, of: image, screen: screen, orientation: orientation)
            if let previous,
               changedFraction(from: previous, to: current, above: 2) <= 0.001 {
                return (frame, current)
            }
            previous = current
            Thread.sleep(forTimeInterval: 0.16)
        }
        return try XCTUnwrap(nil as (XCUIScreenshot, [UInt8])?,
                             "Need two settled captures before the first rename")
    }

    private func meanShift(at indices: [Int], from before: [UInt8], to after: [UInt8]) -> Double {
        XCTAssertEqual(before.count, after.count)
        let total = indices.reduce(0) { $0 + Int(after[$1]) - Int(before[$1]) }
        return Double(total) / Double(indices.count)
    }

    private func changedFraction(from before: [UInt8], to after: [UInt8], above threshold: Int) -> Double {
        XCTAssertEqual(before.count, after.count)
        let changed = zip(before, after).reduce(0) { count, pair in
            count + (abs(Int(pair.0) - Int(pair.1)) > threshold ? 1 : 0)
        }
        return Double(changed) / Double(before.count)
    }

    private func luminance(in region: CGRect, of image: CGImage, screen: CGRect,
                           orientation: UIDeviceOrientation) throws -> [UInt8] {
        let local = region.offsetBy(dx: -screen.minX, dy: -screen.minY)
        let rotated = (image.width > image.height) != (screen.width > screen.height)
        let crop: CGRect
        let pixelWidth: CGFloat
        let pixelHeight: CGFloat
        if rotated {
            XCTAssertEqual(orientation, .landscapeLeft, "Landscape captures can keep native portrait pixels")
            crop = CGRect(x: screen.height - local.maxY, y: local.minX, width: local.height, height: local.width)
            pixelWidth = screen.height
            pixelHeight = screen.width
        } else {
            crop = local
            pixelWidth = screen.width
            pixelHeight = screen.height
        }
        let scale = CGFloat(image.width) / pixelWidth
        XCTAssertEqual(scale, CGFloat(image.height) / pixelHeight, accuracy: 0.01)
        let pixels = crop.applying(.init(scaleX: scale, y: scale)).integral
        let patch = try XCTUnwrap(image.cropping(to: pixels))
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let width = patch.width, height = patch.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(patch, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: 0, to: rgba.count, by: 4).map { offset in
            UInt8((54 * Int(rgba[offset]) + 183 * Int(rgba[offset + 1]) + 19 * Int(rgba[offset + 2])) >> 8)
        }
    }
}

final class TmuxWindowListHarnessTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("the tab strip and its overflow list are iPad-only")
        }
    }

    private func launchWindowListHarness() -> XCUIApplication {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_TMUX_WINDOW_LIST_HARNESS"] = "1"
        app.launch()
        XCTAssertTrue(
            app.descendants(matching: .any)["tmux-window-list-harness"]
                .waitForExistence(timeout: 8)
        )
        return app
    }

    private func openWindowList(in app: XCUIApplication) {
        let chevron = app.buttons["tmux-tab-overflow"]
        XCTAssertTrue(
            chevron.waitForExistence(timeout: 5),
            "a 16-window strip must overflow and show the chevron"
        )
        chevron.tap()
        XCTAssertTrue(
            app.buttons["tmux-window-list-15-row"].waitForExistence(timeout: 5),
            "the popover should open with the active window's row on screen"
        )
    }

    func testScrollingGlassTabsDoNotCoverTrailingButtons() throws {
        guard #available(iOS 26, *) else { throw XCTSkip("native Liquid Glass requires iPadOS 26") }
        for material in ["liquidGlass", "frosted", "solid"] {
            try XCTContext.runActivity(named: "tab strip clipping: \(material)") { _ in
                XCUIDevice.shared.orientation = .landscapeLeft
                let app = XCUIApplication()
                app.launchEnvironment["TESSERA_TMUX_WINDOW_LIST_HARNESS"] = "1"
                app.launchEnvironment["TESSERA_TMUX_TAB_STRIP_CLIP_HARNESS"] = "1"
                app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = material
                app.launchArguments += skipsWhatsNewArguments
                app.launch()
                defer {
                    if (testRun?.failureCount ?? 0) > 0 {
                        _ = retainTabStripScreenshot("\(material)-failure")
                    }
                    app.terminate()
                }

                let strip = app.scrollViews["tmux-tab-strip"]
                XCTAssertTrue(strip.waitForExistence(timeout: 8))
                XCTAssertGreaterThan(app.frame.width, app.frame.height)
                let buttonIDs = ["tmux-tab-overflow", "tmux-new-window", "session-find", "session-files", "session-more"]
                let buttons = buttonIDs.map { app.descendants(matching: .any)[$0].firstMatch }
                for button in buttons { XCTAssertTrue(button.waitForExistence(timeout: 5)) }
                let frames = buttons.map(\.frame)
                let screen = app.frame

                // The first screenshot exercises the deferred on-appear
                // reveal, including the chevron's late viewport shrink.
                waitForRevealedTab(5, in: app, strip: strip)
                let appeared = retainTabStripScreenshot("\(material)-last-on-appear")
                app.buttons["tmux-clip-select-first"].tap()
                waitForRevealedTab(1, in: app, strip: strip)
                let baseline = retainTabStripScreenshot("\(material)-first-at-start")
                try assertTrailingButtonPixels(baseline, match: appeared, frames: frames,
                                               names: buttonIDs, screen: screen)

                app.buttons["tmux-clip-select-last"].tap()
                waitForRevealedTab(5, in: app, strip: strip)
                let selected = retainTabStripScreenshot("\(material)-last-after-switch")
                try assertTrailingButtonPixels(baseline, match: selected, frames: frames,
                                               names: buttonIDs, screen: screen)
                let lastLabel = app.descendants(matching: .any)["tmux-window-5-tab"].firstMatch
                let revealedLabelX = lastLabel.frame.minX
                let revealedCloseX = app.buttons["tmux-window-5-close"].frame.maxX

                // Move the still-active last capsule partly beyond the right
                // edge. With a bar-wide glass container its glass/label can
                // paint over utilities even though all remain hittable.
                let start = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
                start.press(forDuration: 0.05,
                            thenDragTo: start.withOffset(CGVector(dx: 180, dy: 0)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
                Thread.sleep(forTimeInterval: 0.6) // scroll and glass interaction settle
                let scrolled = retainTabStripScreenshot("\(material)-last-partially-clipped")
                XCTAssertEqual(app.staticTexts["tmux-window-active-value"].value as? String, "@5")
                // XCUI may zero a fully clipped close button's frame. Infer
                // its end from the still-visible label's displacement instead.
                let displacement = lastLabel.frame.minX - revealedLabelX
                XCTAssertGreaterThan(displacement, 100, "the gesture must actually scroll the strip")
                XCTAssertGreaterThan(revealedCloseX + displacement, strip.frame.maxX + 100,
                                     "the active capsule must extend across the utility region before clipping")
                XCTAssertLessThan(lastLabel.frame.minX, strip.frame.maxX - 20,
                                  "keep part of the active tab inside the strip")
                for (button, frame) in zip(buttons, frames) {
                    XCTAssertEqual(button.frame.minX, frame.minX, accuracy: 0.5)
                    XCTAssertEqual(button.frame.minY, frame.minY, accuracy: 0.5)
                    XCTAssertEqual(button.frame.width, frame.width, accuracy: 0.5)
                    XCTAssertEqual(button.frame.height, frame.height, accuracy: 0.5)
                }
                try assertTrailingButtonPixels(baseline, match: scrolled, frames: frames,
                                               names: buttonIDs, screen: screen)
                // Find and Files stay on the bar; Home moved into More.
                app.buttons["session-more"].tap()
                let home = app.buttons["session-home"]
                XCTAssertTrue(home.waitForExistence(timeout: 5))
                XCTAssertTrue(home.isHittable)
            }
        }
    }

    private func waitForRevealedTab(_ id: Int, in app: XCUIApplication, strip: XCUIElement) {
        let tab = app.descendants(matching: .any)["tmux-window-\(id)-tab"].firstMatch
        let close = app.buttons["tmux-window-\(id)-close"]
        let active = app.staticTexts["tmux-window-active-value"]
        let revealed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let viewport = strip.frame
            return active.value as? String == "@\(id)" && tab.exists && close.exists
                && tab.frame.width > 0 && close.frame.width > 0
                && tab.frame.minX >= viewport.minX - 1 && close.frame.maxX <= viewport.maxX + 1
        }, object: nil)
        // One evaluation queries five elements; a loaded simulator can spend
        // several seconds per query, so 5 s allowed less than one pass. The
        // failure names the clause that never held.
        let result = XCTWaiter.wait(for: [revealed], timeout: 30)
        let tabs = app.descendants(matching: .any).matching(identifier: "tmux-window-\(id)-tab").count
        let actives = app.staticTexts.matching(identifier: "tmux-window-active-value").count
        XCTAssertEqual(result, .completed,
                       "the entire active tab, including its X, must be inside the strip: active=\(active.value ?? "nil") "
                       + "(\(actives) matches) tab=\(tab.exists ? "\(tab.frame)" : "missing") (\(tabs) matches) "
                       + "close=\(close.exists ? "\(close.frame)" : "missing") strip=\(strip.frame)")
        Thread.sleep(forTimeInterval: 0.6) // reveal/fade/glass animations finish before sampling
    }

    private func retainTabStripScreenshot(_ name: String) -> XCUIScreenshot {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return screenshot
    }

    private func assertTrailingButtonPixels(_ baseline: XCUIScreenshot, match actual: XCUIScreenshot,
                                           frames: [CGRect], names: [String], screen: CGRect) throws {
        // Sample the whole hit frame, including the glyph and the backdrop
        // around it. Hittability cannot detect a non-hit-testing glass overlay.
        let regions: [[CGPoint]] = frames.map { frame in
            stride(from: frame.minY + 0.5, to: frame.maxY, by: 1).flatMap { y in
                stride(from: frame.minX + 0.5, to: frame.maxX, by: 1).map { x in CGPoint(x: x, y: y) }
            }
        }
        let expected = try tabStripPixels(baseline, screen: screen, points: regions.flatMap { $0 })
        let observed = try tabStripPixels(actual, screen: screen, points: regions.flatMap { $0 })
        var offset = 0
        for (name, points) in zip(names, regions) {
            XCTAssertFalse(points.isEmpty, "\(name) must have a visible frame")
            var totalDelta = 0
            var changed = 0
            for index in offset..<(offset + points.count) {
                let delta = (0..<3).map { abs(expected[index][$0] - observed[index][$0]) }
                totalDelta += delta.reduce(0, +)
                if delta.max()! > 24 { changed += 1 }
            }
            let meanDelta = Double(totalDelta) / Double(max(1, points.count * 3))
            let changedFraction = Double(changed) / Double(max(1, points.count))
            XCTAssertLessThanOrEqual(meanDelta, 3, "\(name): mean RGB change \(meanDelta)/255")
            XCTAssertLessThanOrEqual(changedFraction, 0.02, "\(name): \(changedFraction * 100)% of pixels changed >24/255")
            offset += points.count
        }
    }

    private func tabStripPixels(_ screenshot: XCUIScreenshot, screen: CGRect,
                                points: [CGPoint]) throws -> [[Int]] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn, "Decode the screenshot as RGBA8 sRGB")
        // Landscape XCUIScreen captures can retain native portrait pixels.
        // Map interface points just as VisualCaptureProbe does; do not assume
        // that screenshot.image dimensions follow XCUIElement frames.
        let rotated = (width > height) != (screen.width > screen.height)
        let orientation = XCUIDevice.shared.orientation
        if rotated {
            XCTAssertTrue(orientation == .landscapeLeft || orientation == .landscapeRight)
        }
        let scaleX = CGFloat(width) / (rotated ? screen.height : screen.width)
        let scaleY = CGFloat(height) / (rotated ? screen.width : screen.height)
        XCTAssertEqual(scaleX, scaleY, accuracy: 0.01)
        return try points.map { point in
            let px = point.x - screen.minX, py = point.y - screen.minY
            let mapped: CGPoint
            if !rotated { mapped = CGPoint(x: px, y: py) }
            else if orientation == .landscapeRight { mapped = CGPoint(x: py, y: screen.width - px) }
            else { mapped = CGPoint(x: screen.height - py, y: px) }
            let x = Int((mapped.x * scaleX).rounded(.down))
            let y = Int((mapped.y * scaleY).rounded(.down))
            let offset = try XCTUnwrap((0..<width).contains(x) && (0..<height).contains(y)
                ? (y * width + x) * 4 : nil, "Sample must lie on screen: \(point)")
            return (0..<4).map { Int(pixels[offset + $0]) }
        }
    }

    func testMultiPaneCloseFromListConfirmsAfterPopoverDismiss() throws {
        // Pin for the popover→alert hop: the confirmation is staged until
        // the popover's dismiss completes (content onDisappear); if UIKit
        // drops the presentation mid-transition, this alert never appears
        // and the X is silently dead for split windows.
        let app = launchWindowListHarness()
        defer { app.terminate() }
        openWindowList(in: app)

        app.buttons["tmux-window-list-14-close"].tap()
        XCTAssertTrue(
            app.buttons["Close All 2 Panes"].waitForExistence(timeout: 5),
            "the confirmation must survive the popover dismiss transition"
        )
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "contains 2 panes")
            ).firstMatch.exists,
            "confirmation should disclose the pane count"
        )
        app.buttons["Cancel"].firstMatch.tap()

        openWindowList(in: app)
        XCTAssertTrue(
            app.buttons["tmux-window-list-14-close"].waitForExistence(timeout: 3),
            "cancelling must preserve the split window"
        )
    }

    func testLayoutPendingWindowConfirmsAndHydratedSinglePaneDoesNot() throws {
        // @16's %window-add details query is never answered by the harness:
        // its pane count is still a guess (link-window/move-window can add
        // an already-split window), so closing it must fail closed with a
        // confirmation during the gap.
        let app = launchWindowListHarness()
        defer { app.terminate() }
        openWindowList(in: app)

        app.buttons["tmux-window-list-16-close"].tap()
        XCTAssertTrue(
            app.buttons["Close Window"].waitForExistence(timeout: 5),
            "closing a layout-pending window must ask first"
        )
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "still syncing")
            ).firstMatch.exists,
            "the pending confirmation should explain the layout is syncing"
        )
        app.buttons["Cancel"].firstMatch.tap()

        // A hydrated single-pane window still closes immediately from the
        // open list — no alert, its row disappears in place.
        openWindowList(in: app)
        app.buttons["tmux-window-list-13-close"].tap()
        XCTAssertTrue(
            app.buttons["tmux-window-list-13-close"].waitForNonExistence(timeout: 3),
            "hydrated single-pane close from the list must be immediate"
        )
        XCTAssertFalse(app.buttons["Cancel"].exists)
    }
}

final class AccessoryEditorHarnessTests: XCTestCase {
    func testPreviewTapStillRemovesChip() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_ACCESSORY_EDITOR_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        openAccessoryLayout(in: app)
        let preview = app.scrollViews["accessory-bar-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        let escape = preview.descendants(matching: .any)["Escape"]
        XCTAssertTrue(escape.waitForExistence(timeout: 5))

        escape.tap()
        XCTAssertFalse(escape.waitForExistence(timeout: 2))
    }

    func testPreviewScrollsHorizontallyOverReorderGestures() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_ACCESSORY_EDITOR_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        openAccessoryLayout(in: app)
        let preview = app.scrollViews["accessory-bar-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        // Chips surface under their display name, not their raw value — the
        // sibling tests above match "Escape" and "Left arrow" the same way
        // (AccessoryChip.displayName, Keyboard/AccessoryChip.swift:171).
        // Matching "tilde" found nothing, so this case had been red since it
        // was written.
        let trailingChip = preview.descendants(matching: .any)["Tilde"]
        XCTAssertTrue(trailingChip.waitForExistence(timeout: 5))

        // The behaviour under test only exists when the chip row overflows its
        // container. On a regular-width iPad all ten seeded chips fit, so there
        // is nothing to scroll and the swipe is a no-op — that is a property of
        // the device, not a defect, so skip rather than fail. Verified: passes
        // on iPhone 17 Pro, fits without overflow on iPad Pro 11-inch.
        try XCTSkipUnless(
            trailingChip.frame.maxX > preview.frame.maxX,
            "chip row fits without overflow on this device; horizontal scrolling is not exercised"
        )

        // A loaded simulator can deliver a swipe's moves late enough for the
        // chip long press to recognize first. That reorders a chip but never
        // moves the trailing one left, so retry it; a swipe the reorder
        // gesture always captures still fails every attempt.
        var scrolled = false
        for _ in 0..<3 where !scrolled {
            let initialX = trailingChip.frame.minX
            preview.swipeLeft()
            scrolled = eventually { trailingChip.frame.minX < initialX - 20 }
        }
        XCTAssertTrue(
            scrolled,
            "a quick horizontal swipe should scroll the Preview instead of being captured by chip reorder gestures"
        )
    }

    func testPreviewStillLongPressReorders() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_ACCESSORY_EDITOR_HARNESS"] = "1"
        app.launch()
        defer { app.terminate() }

        openAccessoryLayout(in: app)
        let preview = app.scrollViews["accessory-bar-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        let escape = preview.descendants(matching: .any)["Escape"]
        let leftArrow = preview.descendants(matching: .any)["Left Arrow"]
        XCTAssertTrue(escape.waitForExistence(timeout: 5))
        XCTAssertTrue(leftArrow.waitForExistence(timeout: 5))

        // A loaded simulator can hand the app the touch-down, the hold and the
        // first drag moves in one late batch; the long press (0.22 s, 10 pt)
        // then sees the movement first and the scroll view takes the drag.
        // Hold well past the threshold, and retry a drag that only scrolled;
        // a reorder that never works still fails every attempt.
        var moved = false
        for _ in 0..<3 where !moved {
            let initialX = escape.frame.minX
            escape.press(forDuration: 1.0, thenDragTo: leftArrow)
            moved = eventually { escape.frame.minX > initialX + 20 }
        }
        XCTAssertTrue(moved, "holding before dragging should still reorder Preview chips")
    }

    private func openAccessoryLayout(in app: XCUIApplication) {
        let layout = app.buttons["Accessory Bar Layout"]
        for _ in 0..<8 where !layout.exists || !layout.isHittable { app.swipeUp() }
        XCTAssertTrue(layout.exists)
        layout.tap()
        let preview = app.scrollViews["accessory-bar-preview"]
        for _ in 0..<8 where !preview.exists { app.swipeUp() }
    }

    /// Polls `condition` for up to `timeout`; one accessibility lookup has
    /// taken seconds on a loaded simulator.
    private func eventually(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}

/// Host-free regression for the takeover veil. The tmux chip and the veil
/// read the controller's one presentation (S3′), so they react to the same
/// peer authority update, and a tap reaches the shared reducer.
final class GridAuthorityEventHarnessTests: XCTestCase {
    func testPeerAuthorityShowsFullTakeoverOverlayInLandscape() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_GRID_AUTHORITY_HARNESS"] = "1"
        app.launch()

        XCTAssertTrue(
            app.descendants(matching: .any)["grid-authority.direct-chip"]
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(
            app.descendants(matching: .any)["grid-authority.portable-overlay"]
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(app.buttons["Take Back Control"].exists)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "grid-authority-takeover-landscape"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTakeBackFromTheVeilPresentsProgress() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_GRID_AUTHORITY_HARNESS"] = "1"
        app.launch()

        XCTAssertTrue(
            app.descendants(matching: .any)["grid-authority.direct-chip"]
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(
            app.descendants(matching: .any)["grid-authority.portable-overlay"]
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(app.buttons["Take Back Control"].exists)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "grid-authority-take-back-landscape"
        attachment.lifetime = .keepAlways
        add(attachment)

        app.buttons["Take Back Control"].tap()
        XCTAssertTrue(
            app.staticTexts["Taking back control…"].waitForExistence(timeout: 2),
            "a tap on the veil starts the claim through the command facade"
        )
        XCTAssertFalse(app.buttons["Take Back Control"].exists)
    }

}

/// Host-free check of the production shell's show-edge app facts. A cold
/// launch posts no willEnterForeground and reads `applicationState` as
/// background while ContentView is built: fed only by those, the coordinator
/// stayed in the background, so a restored session was never shown (and never
/// took control) until the app had been backgrounded once.
final class SessionShowEdgeLaunchTests: XCTestCase {
    func testColdLaunchAndReturnCountAsForeground() {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SHOW_EDGE_PROBE"] = "1"
        app.launch()

        let probe = app.descendants(matching: .any)["show-edges.app-facts"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "the production shell publishes its app facts")
        // The lock is its own fact; only the foreground fact and its
        // transitions are graded here.
        XCTAssertTrue(
            wait(for: probe, labelContains: ["foreground=true", "foregroundChanges=1"]),
            "a cold launch is a foreground, with no background round trip: \(probe.label)"
        )

        XCTAssertTrue(app.sendToBackground(), "home backgrounds the app")
        app.activate()
        XCTAssertTrue(
            wait(for: probe, labelContains: ["foreground=true", "foregroundChanges=3"]),
            "the background and the return each reach the coordinator once: \(probe.label)"
        )
    }

    private func wait(for element: XCUIElement, labelContains texts: [String]) -> Bool {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: texts.map {
            NSPredicate(format: "label CONTAINS %@", $0)
        })
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 10) == .completed
    }
}

/// Host-free coverage for the simulator-only Handoff descriptor injector.
///
/// A never-seen descriptor must stop at local credential setup. These tests
/// intentionally never tap Connect: initiating a fixture/user-host connection
/// through UI automation would violate the integration contract. The tmux and
/// plain-shell forms are the UI-observable continuation distinction available
/// without seeding a credentialed SwiftData host inside production code.
final class ContinuityHarnessTests: XCTestCase {
    func testQROfferKeepsGuidanceAndCancelReachable() {
        assertQROffer(orientation: .landscapeLeft)
    }

    func testQROfferCompactPortrait() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        assertQROffer(orientation: .portrait)
    }

    private func assertQROffer(orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments = skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_QR_REVIEW"] = "send"
        app.launch()
        XCTAssertTrue(app.staticTexts["Scan with Your Other Device"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        XCTAssertTrue(app.staticTexts["Next, compare a six-digit code on both screens."].exists)
        // app.screenshot() crops a portrait-sized region out of landscape on
        // iPhone in this Xcode runtime. Capture the actual display instead.
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "QR offer native layout"
        capture.lifetime = .keepAlways
        add(capture)
        let code = app.images["Pairing QR code"]
        XCTAssertTrue(code.waitForExistence(timeout: 8))
        app.swipeUp()
        let scrolled = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        scrolled.name = "QR offer scrolled code and next step"
        scrolled.lifetime = .keepAlways
        add(scrolled)
        // On a landscape iPhone, a default-speed swipe on the app often stops
        // this sheet partway (cancel left 230 pt above the screen) and further
        // fast swipes leave it there; a slow swipe on the scroll view returns
        // to the top every time.
        let cancel = app.buttons["Cancel"]
        app.scrollViews.firstMatch.swipeDown(velocity: .slow)
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
    }

    func testQRManualEntryRemainsUsableWithSoftwareKeyboard() {
        assertQRManualEntry(orientation: .landscapeLeft)
    }

    func testQRManualEntryCompactPortrait() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        assertQRManualEntry(orientation: .portrait)
    }

    private func assertQRManualEntry(orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchArguments = skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_QR_REVIEW"] = "receive"
        app.launch()
        // Resolve the first-use permission sheet before finding/tapping the
        // disclosure. XCTest's default interruption handler otherwise replays
        // the tap after unavailable-camera handling has already expanded it,
        // accidentally collapsing the fallback again.
        // iOS 26 titles it "“Tessera” would like to access the Camera.", iOS 27
        // "Allow “Tessera” to access your camera?".
        let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .alerts.matching(NSPredicate(format: "label CONTAINS[c] %@", "camera")).firstMatch
        if permission.waitForExistence(timeout: 3) {
            permission.buttons["Allow"].tap()
        }
        let entry = app.descendants(matching: .any)["pairing.manual-text"]
        let disclosure = app.buttons["Enter a Pairing Code Instead"]
        XCTAssertTrue(disclosure.waitForExistence(timeout: 10))
        // Unavailable-camera handling expands the fallback on its own, later
        // on some devices than others, so a tap can race it and collapse the
        // fallback. Tap only while the disclosure still reads collapsed.
        let expandDeadline = Date().addingTimeInterval(10)
        while !entry.waitForExistence(timeout: 2), Date() < expandDeadline {
            if disclosure.images["collapsed"].exists { disclosure.tap() }
        }
        XCTAssertTrue(app.buttons["Use Code"].waitForExistence(timeout: 5))
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertTrue(entry.tapForKeyboardFocus(), "the pairing field takes keyboard focus")
        entry.typeText("not-a-valid-pairing-code")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "exercise the actual software keyboard")
        XCTAssertTrue(app.buttons["Use Code"].isHittable)
        app.buttons["Use Code"].tap()
        XCTAssertTrue(app.staticTexts["This code is invalid or expired. Ask the other device to show a new pairing code."].waitForExistence(timeout: 5))
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "QR invalid manual entry with keyboard"
        capture.lifetime = .keepAlways
        add(capture)
        // Invalid input must remain on the inert scanner, never open a socket.
        XCTAssertTrue(app.staticTexts["Scan Pairing Code"].exists)
    }

    func testSSHContinueDescriptorUsesNamedTmuxAndCredentialGate() throws {
        try assertCredentialRoute(
            // Include a non-base64 separator so the DEBUG hook selects its
            // mnemonic path rather than interpreting the token as payload.
            harnessValue: "ssh-tmux",
            transportDescription: "Single SSH connection; tmux tabs stay on the main session.",
            expectsTmux: true
        )
    }

    func testMoshContinueDescriptorUsesNamedTmuxAndCredentialGate() throws {
        try assertCredentialRoute(
            harnessValue: "mosh-tmux",
            transportDescription: "Mosh terminal over UDP; tmux tabs use a second SSH side channel.",
            expectsTmux: true
        )
    }

    func testSSHReconnectDescriptorUsesPlainShellAndCredentialGate() throws {
        try assertCredentialRoute(
            harnessValue: "plain-ssh",
            transportDescription: "Single SSH connection; tmux tabs stay on the main session.",
            expectsTmux: false
        )
    }

    func testMoshReconnectDescriptorUsesPlainShellAndCredentialGate() throws {
        try assertCredentialRoute(
            harnessValue: "plain-mosh",
            transportDescription: "Mosh terminal over UDP; tmux tabs use a second SSH side channel.",
            expectsTmux: false
        )
    }

    func testMatchedSSHContinueShowsContinueLabelAndExactResolution() throws {
        try assertMatchedRoute(
            harnessValue: "match-exact-ssh-tmux",
            actionLabel: "Could not continue",
            address: "exact-ssh-tmux.continuity.invalid",
            resolution: "exact saved-host match"
        )
    }

    func testMatchedMoshContinueShowsContinueLabelAndEndpointResolution() throws {
        try assertMatchedRoute(
            harnessValue: "match-endpoint-mosh-tmux",
            actionLabel: "Could not continue",
            address: "endpoint-mosh-tmux.continuity.invalid",
            resolution: "endpoint saved-host match"
        )
    }

    func testMatchedSSHReconnectShowsReconnectLabelAndExactResolution() throws {
        try assertMatchedRoute(
            harnessValue: "match-exact-plain-ssh",
            actionLabel: "Could not reconnect",
            address: "exact-plain-ssh.continuity.invalid",
            resolution: "exact saved-host match"
        )
    }

    func testMatchedMoshReconnectShowsReconnectLabelAndEndpointResolution() throws {
        try assertMatchedRoute(
            harnessValue: "match-endpoint-plain-mosh",
            actionLabel: "Could not reconnect",
            address: "endpoint-plain-mosh.continuity.invalid",
            resolution: "endpoint saved-host match"
        )
    }

    func testLockedContinuationRemainsHiddenUntilReplay() throws {
        try requireHarnessEnvironment()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_CONTINUITY_HARNESS"] = "locked-ssh-tmux"
        app.launch()
        defer { app.terminate() }

        let source = app.staticTexts["From your other device"]
        XCTAssertFalse(
            source.exists,
            "a descriptor received behind the lock boundary became visible before replay"
        )
        XCTAssertTrue(
            source.waitForExistence(timeout: 10),
            "the stashed descriptor was not replayed after the harness unlock boundary"
        )
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.exists)
        cancel.tap()
    }

    func testInformedTOFUMatchPromotesTrustedAction() throws {
        try assertInformedTOFU(
            mode: "match",
            message: "Matches the key iPad trusts.",
            primaryAction: "Trust & Connect",
            safeTerminalAction: "Cancel"
        )
    }

    func testInformedTOFUMismatchPromotesSafeAction() throws {
        try assertInformedTOFU(
            mode: "mismatch",
            message: "Differs from the key iPad trusts. Verify out of band before connecting.",
            primaryAction: "Don't Connect",
            safeTerminalAction: "Don't Connect",
            secondaryAction: "Trust Anyway"
        )
    }

    private func assertCredentialRoute(
        harnessValue: String,
        transportDescription: String,
        expectsTmux: Bool
    ) throws {
        guard ProcessInfo.processInfo.environment["TESSERA_CONTINUITY_CAPTURE"] == "1" else {
            throw XCTSkip(
                "continuity descriptor injection is driven by scripts/integration/run-integration-tests.sh"
            )
        }

        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_CONTINUITY_HARNESS"] = harnessValue
        app.launch()
        defer {
            // Keep the next case independent even when an assertion above
            // fails before the normal Cancel path.
            let bootstrapClose = app.buttons["Close"].firstMatch
            if bootstrapClose.exists && bootstrapClose.isHittable {
                bootstrapClose.tap()
            }
            let editorCancel = app.buttons["Cancel"].firstMatch
            if editorCancel.exists && editorCancel.isHittable {
                editorCancel.tap()
            }
            app.terminate()
        }

        let title = app.staticTexts["Add Host & Connect"]
        XCTAssertTrue(
            title.waitForExistence(timeout: 10),
            "the injected descriptor did not reach the continuation credential editor"
        )
        XCTAssertTrue(app.staticTexts["From your other device"].exists)
        XCTAssertTrue(app.staticTexts["Authenticate to continuity harness"].exists)
        XCTAssertTrue(app.secureTextFields["Password"].exists)
        XCTAssertTrue(app.staticTexts[transportDescription].exists)

        let primaryLabel = UIDevice.current.userInterfaceIdiom == .phone
            ? "Add & Connect"
            : "Connect"
        let connect = app.buttons[primaryLabel]
        XCTAssertTrue(
            connect.exists,
            "the continuation editor did not expose its \(primaryLabel) action"
        )
        XCTAssertFalse(
            connect.isEnabled,
            "a secret-free descriptor must not bypass this device's credential gate"
        )

        if UIDevice.current.userInterfaceIdiom == .phone {
            if expectsTmux {
                XCTAssertTrue(app.staticTexts["Continue tmux Session"].exists)
                XCTAssertTrue(
                    app.staticTexts["continuity-harness"].exists,
                    "the compact Continue summary lost the exact tmux rendezvous"
                )
            } else {
                XCTAssertTrue(app.staticTexts["Reconnect with a New Shell"].exists)
                XCTAssertFalse(app.staticTexts["continuity-harness"].exists)
            }
        } else if expectsTmux {
            XCTAssertTrue(
                app.staticTexts["tmux Session Name"].exists,
                "a Continue descriptor must preserve its exact named-tmux route"
            )
            let tmuxName = app.textFields.matching(
                NSPredicate(format: "value == %@", "continuity-harness")
            ).firstMatch
            XCTAssertTrue(tmuxName.exists)
            XCTAssertEqual(tmuxName.value as? String, "continuity-harness")
            XCTAssertFalse(app.staticTexts["Launch Command"].exists)
        } else {
            XCTAssertTrue(
                app.staticTexts["Launch Command"].exists,
                "a Reconnect descriptor must remain an honest plain-shell route"
            )
            XCTAssertFalse(app.staticTexts["tmux Session Name"].exists)
        }

        // Cancel deletes the temporary SwiftData prefill so each of the four
        // transport/mode cases starts from the same never-seen-host boundary.
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.exists)
        cancel.tap()
        XCTAssertFalse(title.waitForExistence(timeout: 3))
    }

    private func assertMatchedRoute(
        harnessValue: String,
        actionLabel: String,
        address: String,
        resolution: String
    ) throws {
        try requireHarnessEnvironment()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_CONTINUITY_HARNESS"] = harnessValue
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts[actionLabel].waitForExistence(timeout: 10))
        XCTAssertTrue(
            app.staticTexts["continuity harness · dev@\(address):22"].exists,
            "the overlay did not render the injected descriptor endpoint"
        )
        XCTAssertTrue(
            app.staticTexts[
                "Harness resolved an \(resolution) and stopped before connecting."
            ].exists,
            "the DEBUG resolver oracle reached a different route"
        )
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.exists)
        close.tap()
    }

    private func assertInformedTOFU(
        mode: String,
        message: String,
        primaryAction: String,
        safeTerminalAction: String,
        secondaryAction: String? = nil
    ) throws {
        try requireHarnessEnvironment()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_CONTINUITY_HOSTKEY_HARNESS"] = mode
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons[primaryAction].exists)
        if let secondaryAction {
            XCTAssertTrue(app.buttons[secondaryAction].exists)
        }
        let terminal = app.buttons[safeTerminalAction]
        XCTAssertTrue(terminal.exists)
        terminal.tap()
        XCTAssertFalse(app.staticTexts[message].waitForExistence(timeout: 3))
    }

    private func requireHarnessEnvironment() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_CONTINUITY_CAPTURE"] == "1" else {
            throw XCTSkip(
                "continuity descriptor injection is driven by scripts/integration/run-integration-tests.sh"
            )
        }
    }
}

/// Exercises the primary buttons on every browse surface in portrait and
/// landscape, on both device idioms, and reports all dead taps at once
/// instead of stopping at the first.
final class OrientationButtonSweepTests: XCTestCase {
    private var failures: [String] = []
    private var app: XCUIApplication!

    func testIPadPortraitSweep() throws { try runPadSweep(.portrait) }
    func testIPadLandscapeSweep() throws { try runPadSweep(.landscapeLeft) }
    func testIPhonePortraitSweep() throws { try runPhoneSweep(.portrait) }
    func testIPhoneLandscapeSweep() throws { try runPhoneSweep(.landscapeLeft) }

    // MARK: - iPad (regular shell)

    private func runPadSweep(_ orientation: UIDeviceOrientation) throws {
        try requireDevice(idiom: .pad)
        launch(orientation)

        // Sidebar starts expanded; its nav rows route to each browse page.
        expect(any("Hide Sidebar"), "sidebar collapse chevron at launch")
        tapAndExpect(button("sidebar-navigation-settings"), button("settings-back-to-tessera"), "sidebar gear -> Settings")
        tapAndExpect(button("settings-section-keys"), any("+ Generate"), "settings keys section", scrollToControl: true)
        tapAndExpect(button("settings-section-known-hosts"), any("Export"), "settings known-hosts section", scrollToControl: true)
        tapAndExpect(button("settings-back-to-tessera"), button("sidebar-navigation-artifacts"), "Settings -> Tessera")
        tapAndExpect(button("sidebar-navigation-artifacts"), text("Your work, open here"), "sidebar artifacts row")
        // The artifacts browser leads its address bar with show sidebar, in
        // place of the floating button and the strip it needs above the bar.
        tapAndExpect(any("Hide Sidebar"), button("artifacts-show-sidebar"), "collapse sidebar on artifacts")
        let showSidebar = button("artifacts-show-sidebar"), address = button("artifacts-address")
        if showSidebar.exists, address.exists {
            let top = app.windows.firstMatch.frame.minY
            if showSidebar.frame.minY - top > 12 || abs(showSidebar.frame.midY - address.frame.midY) > 1 {
                failures.append("ARTIFACTS BAR BELOW A STRIP: show sidebar \(showSidebar.frame), address \(address.frame)")
                snapFailure("artifacts bar below a strip")
            }
        }
        tapAndExpect(showSidebar, any("Hide Sidebar"), "artifacts address bar reveals sidebar")
        // Agent Center leads its thread list header with show sidebar the same
        // way. A portrait shell collapses the sidebar for Agents by itself.
        tapAndExpect(button("agent-sidebar-row"), text("Agents"), "sidebar agents row")
        if any("Hide Sidebar").exists {
            tapAndExpect(any("Hide Sidebar"), button("agent-center-show-sidebar"), "collapse sidebar on agents")
        } else {
            expect(button("agent-center-show-sidebar"), "agents header show sidebar after auto-collapse")
        }
        let agentsShowSidebar = button("agent-center-show-sidebar"), threadsTitle = text("Agents")
        if agentsShowSidebar.exists, threadsTitle.exists {
            let top = app.windows.firstMatch.frame.minY
            if agentsShowSidebar.frame.minY - top > 60 || agentsShowSidebar.frame.minY > threadsTitle.frame.maxY {
                failures.append("AGENTS HEADER BELOW A STRIP: show sidebar \(agentsShowSidebar.frame), title \(threadsTitle.frame)")
                snapFailure("agents header below a strip")
            }
        }
        tapAndExpect(agentsShowSidebar, any("Hide Sidebar"), "agents header reveals sidebar")
        tapAndExpect(any("View All Hosts"), text("No hosts yet"), "sidebar view-all -> landing")

        // Collapse / reveal round-trip.
        tapAndExpect(any("Hide Sidebar"), any("Show Sidebar"), "collapse sidebar")
        tapAndExpect(any("Show Sidebar"), any("Hide Sidebar"), "reveal sidebar")

        // Landing CTAs. ⌘N lives in the ⌘-hold overlay, so neither carries a chip.
        tapAndExpect(button("hosts-new-host"), any("Cancel"), "header new-host chip -> editor")
        note("sidebar state in editor")
        tapAndExpect(any("Cancel"), text("No hosts yet"), "editor cancel -> landing")
        note("sidebar state after editor cancel")
        tapAndExpect(button("Add Your First Host"), any("Cancel"), "empty-state CTA -> editor")
        tapAndExpect(any("Cancel"), text("No hosts yet"), "editor cancel -> landing (2)")
        tapEmptyStateKeyAction("empty-state key action")
        note("sidebar state on keys page")

        // Sidebar + button (re-reveal first if a prior step collapsed it).
        if any("Show Sidebar").exists {
            tapAndExpect(any("Show Sidebar"), any("Hide Sidebar"), "re-reveal before sidebar +")
        }
        tapAndExpect(button("New Host"), any("Cancel"), "sidebar + button -> editor")
        tapAndExpect(any("Cancel"), any("Hide Sidebar"), "editor cancel returns")

        finish(orientation)
    }

    // MARK: - iPhone (compact shell)

    private func runPhoneSweep(_ orientation: UIDeviceOrientation) throws {
        try requireDevice(idiom: .phone)
        launch(orientation)

        expect(app.compactRootTab("hosts"), "compact root tabs at launch")
        tapAndExpect(tab("sessions"), text("No active sessions"), "sessions tab")
        tapAndExpect(tab("artifacts"), text("Your work, open here"), "artifacts tab")
        tapAndExpect(tab("settings"), text("Appearance"), "settings tab")
        tapAndExpect(button("settings-section-keys"), any("+ Generate"), "settings -> keys", scrollToControl: true)
        tapAndExpect(backButton(), button("settings-section-keys"), "keys -> settings")
        tapAndExpect(button("settings-section-known-hosts"), any("known-hosts-page"), "settings -> known hosts", scrollToControl: true)
        tapAndExpect(backButton(), button("settings-section-known-hosts"), "known hosts -> settings")
        tapAndExpect(tab("hosts"), text("No hosts yet"), "hosts tab")

        // Landing CTAs (phone labels carry no ⌘N chip).
        tapAndExpect(button("Add Your First Host"), any("Cancel"), "empty-state CTA -> editor")
        tapAndExpect(any("Cancel"), text("No hosts yet"), "editor cancel -> landing")
        tapEmptyStateKeyAction("empty-state key action")

        finish(orientation)
    }

    // MARK: - Helpers

    /// "Set up as new" leaves a device key, so the empty state either opens
    /// the generator over the keys (no key yet) or shows the keys.
    private func tapEmptyStateKeyAction(_ step: String) {
        let generate = button("Generate a Key"), view = button("View Your Keys")
        let either = app.buttons.matching(NSPredicate(format: "label IN %@", ["Generate a Key", "View Your Keys"])).firstMatch
        guard either.waitForExistence(timeout: 6) else {
            failures.append("CONTROL ABSENT: \(step)")
            snapFailure(step)
            return
        }
        guard generate.exists else {
            tapAndExpect(view, any("+ Generate"), "\(step): view your keys -> keys page")
            return
        }
        tapAndExpect(generate, text("Generate Key"), "\(step): generate a key -> generator")
        tapAndExpect(button("Cancel"), any("+ Generate"), "\(step): cancel -> keys page")
        if !text("Generate Key").waitForNonExistence(timeout: 6) {
            failures.append("GENERATOR STAYED UP: \(step)")
            snapFailure(step)
        }
    }

    private func requireDevice(idiom: UIUserInterfaceIdiom) throws {
        guard UIDevice.current.userInterfaceIdiom == idiom else {
            let expected = idiom == .pad ? "iPad" : "iPhone"
            throw XCTSkip("sweep requires the \(expected) device idiom")
        }
    }

    private func launch(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        app = XCUIApplication()
        app.launchArguments += [
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
        ] + skipsWhatsNewArguments
        app.launch()
    }

    private func finish(_ orientation: UIDeviceOrientation) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: "/tmp/tessera-sweep-\(name.hash)-final.png"))
        app.terminate()
        XCTAssertTrue(
            failures.isEmpty,
            "sweep failures (orientation \(orientation.rawValue)):\n" + failures.joined(separator: "\n")
        )
    }

    private func any(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)[label].firstMatch
    }

    private func button(_ label: String) -> XCUIElement {
        app.buttons[label].firstMatch
    }

    private func text(_ label: String) -> XCUIElement {
        app.staticTexts[label].firstMatch
    }

    private func tab(_ label: String) -> XCUIElement {
        app.compactRootTab(label, timeout: 6)
    }

    /// The navigation back button. Phones draw it in the navigation bar;
    /// iPhone Duo's rail carries it instead, under the same identifier.
    private func backButton() -> XCUIElement {
        let legacy = app.buttons["BackButton"].firstMatch
        return legacy.exists ? legacy : app.navigationBars.buttons.firstMatch
    }

    private func expect(
        _ element: XCUIElement, _ step: String, timeout: TimeInterval = 8
    ) {
        if !element.waitForExistence(timeout: timeout) {
            failures.append("MISSING: \(step)")
            snapFailure(step)
        }
    }

    private func tapAndExpect(
        _ control: XCUIElement, _ outcome: XCUIElement, _ step: String,
        scrollToControl: Bool = false
    ) {
        if scrollToControl { scrollIntoClearView(control) }
        guard control.waitForExistence(timeout: 6) else {
            failures.append("CONTROL ABSENT: \(step)")
            snapFailure(step)
            return
        }
        control.tap()
        if !outcome.waitForExistence(timeout: 6) {
            failures.append("DEAD TAP: \(step)")
            snapFailure(step)
        }
    }

    /// Drags the list until `control` sits clear of the window's top edge and
    /// the tab bar. A swipe flings to the end of the list: in landscape on
    /// iPhone that parked the keys row against the top edge, where its tap
    /// at y 25 was lost although the row read hittable. Each drag holds
    /// before lifting so it leaves no momentum. A missed navigation leaves no
    /// scroll view; the caller records that instead of failing in here.
    private func scrollIntoClearView(_ control: XCUIElement) {
        for _ in 0..<12 {
            let categoryList = app.descendants(matching: .any)["settings-category-list"].firstMatch
            let list = categoryList.exists ? categoryList : app.scrollViews.firstMatch
            guard list.exists else { return }
            let tabBar = app.tabBars.firstMatch
            let bottom = tabBar.exists ? min(list.frame.maxY, tabBar.frame.minY) : list.frame.maxY
            let clear = CGRect(x: list.frame.minX, y: list.frame.minY + 44,
                               width: list.frame.width, height: bottom - list.frame.minY - 88)
            let frame = control.exists ? control.frame : .null
            if !frame.isNull, control.isHittable, clear.contains(CGPoint(x: frame.midX, y: frame.midY)) { return }
            let contentUp = frame.isNull || frame.midY >= clear.midY
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: contentUp ? 0.6 : 0.3))
            let to = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: contentUp ? 0.3 : 0.6))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    private func note(_ label: String) {
        let state = any("Hide Sidebar").exists
            ? "expanded"
            : (any("Show Sidebar").exists ? "collapsed" : "absent")
        NSLog("SWEEP-NOTE \(label): sidebar \(state)")
    }

    private func snapFailure(_ step: String) {
        let slug = step.replacingOccurrences(
            of: "[^a-zA-Z0-9]+", with: "-", options: .regularExpression
        )
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: "/tmp/tessera-sweep-fail-\(slug).png"))
    }
}

/// A plain UIKit-backed input control, with no terminal mounted, distinguishes
/// Simulator keyboard restoration failures from Tessera focus-policy failures.
final class NativeKeyboardEnvironmentProbeTests: XCTestCase {
    enum Result { case restored, initialPresentationUnavailable, reopeningUnavailable }

    func testNativeTextFieldReopensAfterSystemHideWithoutATerminal() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad keyboard control") }
        let result = Self.probeReopen(in: self)
        XCTAssertNotEqual(result, .initialPresentationUnavailable, "Fresh native reference must first show usable input")
        #if targetEnvironment(simulator)
        if result == .reopeningUnavailable { throw XCTSkip("Native UITextField cannot reopen after system Hide in this Simulator; verify on physical iPad") }
        #endif
        XCTAssertEqual(result, .restored, "No TerminalSurfaceBound or keyboard coordinator exists in this native control")
    }

    static func probeReopen(in test: XCTestCase) -> Result {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_HARDWARE_KEY_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SOFTWARE_KEYBOARD_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SOFTWARE_KEYBOARD_REFERENCE"] = "1"
        app.launch()
        defer { app.terminate() }
        let field = app.textFields["hardware-key-local-input"]
        field.tap()
        guard app.keyboards.keys["a"].waitForExistence(timeout: 5),
              app.keyboards.keys["a"].isHittable else {
            print("TESSERA_NATIVE_REFERENCE_INITIAL_PRESENTATION_UNAVAILABLE")
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "native-reference-initial-unavailable"
            attachment.lifetime = .keepAlways
            test.add(attachment)
            return .initialPresentationUnavailable
        }
        let hide = app.keyboards.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'hide' OR label CONTAINS[c] 'dismiss'")).firstMatch
        hide.tap()
        app.buttons["hardware-key-focus"].tap()
        field.tap()
        Thread.sleep(forTimeInterval: 2)
        let restored = app.keyboards.keys["a"].firstMatch.isHittable
        print("TESSERA_NATIVE_REFERENCE_REOPEN \(restored)")
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "native-reference-reopen"
        attachment.lifetime = .keepAlways
        test.add(attachment)
        return restored ? .restored : .reopeningUnavailable
    }
}

final class SoftwareKeyboardDismissalHarnessTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    func testSystemKeyboardDismissalSurvivesUpdatesAndForegroundUntilTerminalTap() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("The system dismiss key belongs to the iPad keyboard")
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness(softwareKeyboard: true)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        let keyboard = app.keyboards.firstMatch
        let hide = keyboard.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'hide' OR label CONTAINS[c] 'dismiss'")).firstMatch
        XCTAssertTrue(hide.exists, "System keyboard controls: \(keyboard.debugDescription)")
        hide.tap()
        app.buttons["keyboard-refresh"].tap()
        captureKeyboardMilestone("system-dismissed")
        XCTAssertEqual(app.staticTexts["keyboard-intent"].label, "dismissed")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "System dismissal must survive SwiftUI updates")
        let terminal = app.descendants(matching: .any)["hardware-key-harness"]
        XCUIDevice.shared.press(.home)
        app.activate()
        app.buttons["keyboard-refresh"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Foreground must preserve dismissal")
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["keyboard-intent"].label, "automatic")
        #if targetEnvironment(simulator)
        if !app.keyboards.keys["b"].firstMatch.isHittable {
            captureKeyboardMilestone("native-restore-unavailable")
            app.terminate()
            // Do not call a missing keyboard a passing restoration. Establish
            // native input unavailable with no terminal mounted before marking
            // this final visual/delivery assertion as environment-limited.
            let reference = NativeKeyboardEnvironmentProbeTests.probeReopen(in: self)
            if reference != .restored {
                throw XCTSkip("Dismissal/foreground/tap policy passed; native UITextField control is also unusable (\(reference)). Physical iPad visual check required")
            }
            XCTFail("Terminal keyboard did not reopen although the native reference control did")
            return
        }
        #endif
        assertSoftwareKeyReachesTerminal("b")
        captureKeyboardMilestone("tap-restored")
    }

    func testExplicitDismissalSurvivesOutputVisibilityRotationAndLocalInput() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad transition fixture") }
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness(softwareKeyboard: true)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.buttons["keyboard-dismiss"].tap()
        for _ in 0..<3 { app.buttons["keyboard-refresh"].tap() }
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertEqual(app.staticTexts["keyboard-intent"].label, "dismissed")
        app.buttons["hardware-key-toggle"].tap()
        app.buttons["hardware-key-toggle"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Revealing a terminal preserves user dismissal")
        XCUIDevice.shared.orientation = .landscapeRight
        // Rotation can finish after XCTest reports the new orientation. Capture
        // and settle before resolving the next button: a stale screen-space
        // coordinate can otherwise tap the terminal and legitimately reopen it.
        captureKeyboardMilestone("explicit-dismissed")
        XCTAssertEqual(app.staticTexts["keyboard-intent"].label, "dismissed")
        app.buttons["keyboard-refresh"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Rotation must not restore dismissed input")
        let field = app.textFields["hardware-key-local-input"]
        field.tap()
        field.typeText("local")
        app.buttons["keyboard-refresh"].tap()
        XCTAssertTrue(field.waitForTextValue("local"), "got \(String(describing: field.value))")
        XCTAssertEqual(app.staticTexts["keyboard-intent"].label, "dismissed")
        captureKeyboardMilestone("local-input")
        app.buttons["hardware-key-focus"].tap()
        app.buttons["keyboard-refresh"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Closing another input preserves terminal dismissal")
        app.buttons["keyboard-show"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["keyboard-intent"].label, "automatic")
        assertSoftwareKeyReachesTerminal()
    }

    func testDismissedMouseReportingTerminalRestoresOnFirstTapWithoutSendingClick() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad transition fixture") }
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness(mouseReporting: true, softwareKeyboard: true)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.buttons["keyboard-dismiss"].tap()
        app.buttons["keyboard-refresh"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let terminal = app.descendants(matching: .any)["hardware-key-harness"]
        let point = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45))
        point.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "1B 5B 3C")).firstMatch.exists)
        assertSoftwareKeyReachesTerminal()
        captureKeyboardMilestone("mouse-restored")
        point.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "1B 5B 3C")).firstMatch.waitForExistence(timeout: 5))
    }

    private func launchHarness(mouseReporting: Bool = false, softwareKeyboard: Bool = true) {
        app = XCUIApplication()
        app.launchArguments += ["-tessera.pref.cursorBlink", "NO"]
        app.launchEnvironment["TESSERA_HARDWARE_KEY_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_HARDWARE_KEY_MOUSE"] = mouseReporting ? "1" : "0"
        app.launchEnvironment["TESSERA_SOFTWARE_KEYBOARD_HARNESS"] = softwareKeyboard ? "1" : "0"
        app.launch()
    }

    private func captureKeyboardMilestone(_ name: String) {
        Thread.sleep(forTimeInterval: 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        print("TESSERA_KEYBOARD_CAPTURE \(name)")
        Thread.sleep(forTimeInterval: 3)
    }

    private func assertSoftwareKeyReachesTerminal(_ character: String = "a") {
        let key = app.keyboards.keys[character].firstMatch
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        XCTAssertTrue(key.isHittable)
        key.tap()
        let hex = String(format: "%02X", character.utf8.first!)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", hex)).firstMatch.waitForExistence(timeout: 5),
                      "Restoration must show a usable software keyboard, not just an accessibility node")
    }
}

/// Hardware-keyboard modifier chords against the real UIKit dispatch order.
/// Only XCUITest can produce a modified UIPress; encoder unit tests cannot pin
/// the dispatch gate that must deliver the chord.
final class HardwareKeyChordHarnessTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        if isIPhoneDuoSimulator {
            throw XCTSkip("the iPhone Duo simulator does not deliver typed keys to the app")
        }
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    func testTypingSurvivesVisibilityAndForegroundTransitions() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness()
        XCTAssertTrue(app.buttons["hardware-key-toggle"].waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: [])
        assertSent("61", "Initial hardware typing")
        for key in ["b", "c", "d"] {
            app.buttons["hardware-key-toggle"].tap()
            app.buttons["hardware-key-toggle"].tap()
            app.typeKey(key, modifierFlags: [])
            assertSent(String(format: "%02X", key.utf8.first!), "Typing after terminal reveal")
        }
        for key in ["e", "h", "i"] {
            XCUIDevice.shared.press(.home)
            app.activate()
            // iPhone Home is portrait. Activation reports runningForeground
            // before the landscape input service has completed its transition;
            // an event injected in that interval is dropped by Simulator even
            // though the responder is restored (a later key works untouched).
            Thread.sleep(forTimeInterval: 3)
            app.typeKey(key, modifierFlags: [])
            assertSent(String(format: "%02X", key.utf8.first!), "Typing after foreground")
        }
        let field = app.textFields["hardware-key-local-input"]
        field.tap()
        app.typeKey("f", modifierFlags: [])
        XCTAssertTrue(field.waitForTextValue("f"), "got \(String(describing: field.value))")
        XCUIDevice.shared.press(.home)
        app.activate()
        Thread.sleep(forTimeInterval: 3)
        app.typeKey("j", modifierFlags: [])
        XCTAssertTrue(field.waitForTextValue("fj"), "Foreground recovery must not steal local text input; got \(String(describing: field.value))")
        app.buttons["hardware-key-focus"].tap()
        app.typeKey("g", modifierFlags: [])
        assertSent("67", "Typing after local text entry")
        captureKeyboardMilestone("foreground")
    }

    func testForegroundRecoveryRespectsLiveInputPermission() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness(blockOnWake: true)
        app.typeKey("a", modifierFlags: [])
        assertSent("61", "Initial hardware typing")
        XCUIDevice.shared.press(.home)
        app.activate()
        Thread.sleep(forTimeInterval: 3)
        app.typeKey("z", modifierFlags: [])
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "7A")).firstMatch.exists,
                       "A locked input policy must block activation reclaim")
    }

    func testMouseReportingTapRestoresHardwareTypingAfterFocusLoss() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness(mouseReporting: true)
        XCTAssertTrue(app.buttons["hardware-key-release"].waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: [])
        assertSent("61", "Initial hardware typing")
        // Model a transient UIKit interaction ending the input session without
        // changing SwiftUI state. The next terminal tap must restore typing.
        app.buttons["hardware-key-release"].tap()
        let terminal = app.descendants(matching: .any)["hardware-key-harness"]
        XCTAssertEqual(terminal.value as? String, "unfocused")
        let point = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.05))
        point.tap()
        app.typeKey("z", modifierFlags: [])
        assertSent("7A", "A mouse-reporting terminal tap must reclaim keyboard focus")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "1B 5B 3C")).firstMatch.exists,
                       "The first tap restores focus without clicking the remote TUI")
        point.tap()
        for suffix in [" 4D   ", " 6D   "] {
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "1B 5B 3C", suffix)).firstMatch.waitForExistence(timeout: 5),
                          "The next tap must deliver both SGR press and release")
        }
        captureKeyboardMilestone("mouse-focus")
    }

    func testBackgroundTerminalCleanupPreservesForegroundHardwareTyping() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        launchHarness()
        XCTAssertTrue(app.buttons["hardware-key-background-cleanup"].waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: [])
        assertSent("61", "Initial hardware typing")
        app.buttons["hardware-key-background-cleanup"].tap()
        app.typeKey("q", modifierFlags: [])
        assertSent("71", "Background session cleanup must preserve the foreground terminal's input")

        let field = app.textFields["hardware-key-local-input"]
        field.tap()
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(field.waitForTextValue("x"), "got \(String(describing: field.value))")
        app.buttons["hardware-key-background-cleanup"].tap()
        app.typeKey("y", modifierFlags: [])
        XCTAssertTrue(field.waitForTextValue("xy"), "Background cleanup must preserve local text entry too; got \(String(describing: field.value))")
        captureKeyboardMilestone("background-cleanup")
    }

    func testShiftReachesTheWireAsAModifier() throws {
        launchHarness()

        let terminal = app.descendants(matching: .any)["hardware-key-harness"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))

        // A bare arrow is SwiftTerm's own path and must be untouched.
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        assertSent("1B 5B 41", "a bare ↑ must still ride SwiftTerm's own path")

        typeChord(XCUIKeyboardKey.upArrow.rawValue, .shift,
                  sends: "1B 5B 31 3B 32 41", "⇧↑ must encode CSI 1;2 A, not a bare CSI A")

        typeChord(XCUIKeyboardKey.leftArrow.rawValue, .shift,
                  sends: "1B 5B 31 3B 32 44", "⇧← must encode CSI 1;2 D")

        typeChord(XCUIKeyboardKey.downArrow.rawValue, [.shift, .control],
                  sends: "1B 5B 31 3B 36 42", "⇧⌃↓ must carry both modifiers (parameter 6)")

        // ⌥← stays meta word-motion: readline binds ESC b, and re-encoding it
        // as CSI 1;3 D would break word jumps in every shell.
        typeChord(XCUIKeyboardKey.leftArrow.rawValue, .option, sends: "1B 62", "⌥← must stay ESC b")
    }

    /// The regression this whole change could plausibly have caused.
    ///
    /// Shift on an ordinary key is not a terminal modifier at all — it is how
    /// the keyboard picks a character, and that character arrives through
    /// `UITextInput`, not through the keyCode switch the fix sits in front of.
    /// A letter or digit matches neither encoding table, so the modified-key
    /// path declines it and the press falls through exactly as before. Typing
    /// is too load-bearing to leave that as an argument.
    func testShiftStillTypesCapitalsAndShiftedPunctuation() throws {
        launchHarness()

        let terminal = app.descendants(matching: .any)["hardware-key-harness"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10))

        app.typeKey("a", modifierFlags: [])
        assertSent("61", "a must send lowercase a")

        typeChord("a", .shift, sends: "41", "⇧a must send capital A, not a modified sequence")

        typeChord("1", .shift, sends: "21", "⇧1 must send !")

        typeChord("2", .shift, sends: "40", "⇧2 must send @")

        // ⌃ and ⌥ on a letter are terminal modifiers and keep their own
        // meanings — the fix must not have swallowed those either.
        typeChord("c", .control, sends: "03", "⌃C must still be 0x03")
    }

    private func launchHarness(mouseReporting: Bool = false, blockOnWake: Bool = false) {
        app = XCUIApplication()
        app.launchEnvironment["TESSERA_HARDWARE_KEY_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_HARDWARE_KEY_MOUSE"] = mouseReporting ? "1" : "0"
        app.launchEnvironment["TESSERA_HARDWARE_KEY_BLOCK_ON_WAKE"] = blockOnWake ? "1" : "0"
        app.launch()
    }

    private func captureKeyboardMilestone(_ name: String) {
        // The integration runner captures the real Metal framebuffer, not
        // XCUITest's black terminal attachments, at these settled milestones.
        print("TESSERA_KEYBOARD_CAPTURE \(name)")
        Thread.sleep(forTimeInterval: 3)
    }

    /// Types a modified key until `hex` reaches the wire, at most three
    /// times. The simulator detaches its synthetic keyboard about 1.3 s after
    /// the last key, and after it attaches again it has dropped a chord's
    /// modifier press before UIKit dispatched it: the app received one press,
    /// a bare ↑, where a passing ⇧↑ delivers ⇧ and then ↑. The encoder is
    /// deterministic, so a broken one still fails every attempt.
    private func typeChord(
        _ key: String,
        _ flags: XCUIElement.KeyModifierFlags,
        sends hex: String,
        _ message: String
    ) {
        for _ in 0..<2 {
            app.typeKey(key, modifierFlags: flags)
            if sentLine(hex).waitForExistence(timeout: 5) { return }
        }
        app.typeKey(key, modifierFlags: flags)
        assertSent(hex, message)
    }

    private func sentLine(_ hex: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", hex)).firstMatch
    }

    private func assertSent(_ hex: String, _ message: String) {
        // Generous for a loaded simulator, where one accessibility lookup
        // has taken over 4 s; a byte that never arrives still fails.
        guard sentLine(hex).waitForExistence(timeout: 15) else {
            // What actually went on the wire is the whole diagnosis: a bare
            // `CSI A` means SwiftTerm claimed the chord at gate 4, nothing at
            // all means it never reached the app.
            let seen = app.staticTexts.allElementsBoundByIndex
                .map(\.label)
                .joined(separator: " | ")
            XCTFail("\(message) — never saw \(hex). Log held: [\(seen)]")
            return
        }
    }
}

/// Not a regression test. Run by hand (`TEST_RUNNER_TESSERA_AX_PROBE=1`)
/// against Tessera already open in the state to inspect: it reads iOS's own
/// accessibility tree, not a host's bridge of it, and never launches,
/// relaunches or ends the app.
final class DuoAccessibilityProbe: XCTestCase, LeavesTheAppRunning {
    func testDescribeTheOpenApp() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TESSERA_AX_PROBE"] == "1",
                          "set TEST_RUNNER_TESSERA_AX_PROBE=1 to probe the open app")
        let app = XCUIApplication(bundleIdentifier: "com.bambouville.TesseraApp")
        try XCTSkipIf(app.state == .notRunning, "open Tessera in the state to probe first")
        // The runner can come forward as it starts; bring the open app back
        // rather than launching it.
        if app.state != .runningForeground { app.activate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        let replies = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'duo-agent-reply'"))
        NSLog("ax-probe keyboard=%d replies=%d", app.keyboards.count, replies.count)
        for reply in replies.allElementsBoundByIndex {
            NSLog("ax-probe %@ label=%@ frame=%@ hittable=%d", reply.identifier, reply.label,
                  NSCoder.string(for: reply.frame), reply.isHittable ? 1 : 0)
        }
        NSLog("ax-probe tree\n%@", app.debugDescription)
    }
}


/// Native Settings navigation and lazy grouped rows, using the host-free shell.
final class SettingsFormsHarnessTests: XCTestCase {
    func testAppearancePushesFontPickerAndReturnsItsSelection() {
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_COMPACT_NAVIGATION_INITIAL_SIZE"] = "compact"
        app.launchArguments = ["-AppleLanguages", "(en)",
            "-tessera.nearbyBootstrap.completed.v1", "YES", "-tessera.pref.hasSeenWelcome", "YES",
            "-tessera.pref.lastSeenWhatsNewVersion", "999.0", "-tessera.pref.terminalFontID", "jetbrains_mono",
            "-tessera.pref.fontSize", "13"]
        app.launch()
        defer { app.terminate() }
        let settings = app.compactRootTab("settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let search = app.textFields["settings-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Appearance\n")
        app.buttons["settings-section-appearance"].tap()
        let font = app.buttons["terminal-font-picker"]
        reveal(font, in: app)
        font.tap()
        let system = app.buttons["terminal-font-option-system"]
        reveal(system, in: app)
        system.tap()
        XCTAssertTrue(system.isSelected)
        app.navigationBars["Terminal Font"].buttons.element(boundBy: 0).tap()
        reveal(font, in: app)
        XCTAssertTrue(font.staticTexts["System"].exists)
        let size = app.steppers["terminal-font-size"]
        reveal(size, in: app)
        size.buttons["Increment"].tap()
        XCTAssertTrue(size.staticTexts["14 pt"].exists)
        reveal(app.staticTexts["terminal-font-preview"], in: app)
    }

    private func reveal(_ row: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 where !row.exists || !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.exists)
        XCTAssertTrue(row.isHittable)
    }
}
