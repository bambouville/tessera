import XCTest

/// Opt-in: run on a fresh disposable simulator with notification permission
/// still not determined. This probe never connects to a host or resets data.
final class AgentNotificationPermissionProbe: XCTestCase {
    func testNotificationKindsAreVisibleAndDisabledWithMasterOff() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_NOTIFICATION_KINDS_UI"] == "1" else {
            throw XCTSkip("requires a disposable notification-kinds fixture")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)",
            "-tessera.nearbyBootstrap.completed.v1", "YES", "-tessera.pref.hasSeenWelcome", "YES",
            "-tessera.pref.lastSeenWhatsNewVersion", "999.0", "-tessera.pref.agentCenterEnabled", "YES",
            "-tessera.pref.agentCenterNotificationsEnabled", "NO"]
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app.launch()
        let tab = app.tabBars.buttons["Settings"]
        let settings = tab.waitForExistence(timeout: 2) ? tab : app.buttons["sidebar-navigation-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let section = app.buttons["settings-section-agents"]
        let search = app.textFields["settings-search"]
        search.tap()
        search.typeText("Agents\n")
        XCTAssertTrue(section.waitForExistence(timeout: 10))
        section.tap()
        for id in ["agent-notify-input", "agent-notify-finished", "agent-notify-failed", "agent-notify-details"] {
            let row = app.descendants(matching: .any).matching(identifier: id).firstMatch
            // Form creates rows lazily; scroll before asserting existence.
            for _ in 0..<8 where !row.exists || !row.isHittable {
                // Exclude the sidebar's category List even before this lazy row exists.
                let detail = NSPredicate(format: "identifier != %@", "settings-category-list")
                let collection = app.collectionViews.matching(detail).firstMatch
                let table = app.tables.matching(detail).firstMatch
                (collection.exists ? collection : table).swipeUp()
            }
            XCTAssertTrue(row.exists)
            XCTAssertFalse(row.isEnabled)
        }
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "agent-notification-kinds-master-off"; capture.lifetime = .keepAlways; add(capture)
    }

    func testRootAgentsTabAsksAndDenialDoesNotShowAnExplanationOrAskAgain() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_NOTIFICATION_PERMISSION_UI"] == "1" else {
            throw XCTSkip("requires a fresh disposable notification-permission fixture")
        }
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
            "-tessera.pref.lastSeenWhatsNewVersion", "999.0",
            "-tessera.pref.agentCenterEnabled", "YES",
            "-tessera.pref.agentCenterNotificationsEnabled", "YES"
        ]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(system.alerts.firstMatch.exists, "launch alone must not ask")
        let agentsTab = app.tabBars.buttons["Agents"]
        let agents = agentsTab.waitForExistence(timeout: 2) ? agentsTab : app.buttons["agent-sidebar-row"]
        XCTAssertTrue(agents.waitForExistence(timeout: 10))
        agents.tap()
        let prompt = system.alerts.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 10), "opening the root agents destination asks")
        let deny = prompt.buttons.matching(NSPredicate(format: "label MATCHES %@", "Don.t Allow")).firstMatch
        XCTAssertTrue(deny.exists)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.lifetime = .keepAlways
        add(capture)
        deny.tap()
        XCTAssertFalse(app.staticTexts["Notifications Denied"].waitForExistence(timeout: 2), "automatic denial must not show the Settings explanation")
        app.terminate()
        app.launch()
        XCTAssertFalse(system.alerts.firstMatch.waitForExistence(timeout: 2))
        let reopenedAgents = app.tabBars.buttons["Agents"].waitForExistence(timeout: 2) ? app.tabBars.buttons["Agents"] : app.buttons["agent-sidebar-row"]
        XCTAssertTrue(reopenedAgents.waitForExistence(timeout: 10))
        reopenedAgents.tap()
        XCTAssertFalse(system.alerts.firstMatch.waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["notification-denied-open-settings"].exists)
    }

    /// Sorts after the root test, which needs the permission still undecided.
    func testSettingsDenialSheetFitsAtLargestTextAndOpensTesseraNotificationSettings() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_NOTIFICATION_PERMISSION_UI"] == "1" else {
            throw XCTSkip("requires a disposable notification-permission fixture")
        }
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
            "-tessera.pref.lastSeenWhatsNewVersion", "999.0",
            "-tessera.pref.agentCenterEnabled", "YES",
            "-tessera.pref.agentCenterNotificationsEnabled", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        app.launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // Deny if this fixture has not been asked yet (the root test may already have).
        let agentsTab = app.tabBars.buttons["Agents"]
        let agents = agentsTab.waitForExistence(timeout: 2) ? agentsTab : app.buttons["agent-sidebar-row"]
        XCTAssertTrue(agents.waitForExistence(timeout: 10))
        agents.tap()
        let prompt = system.alerts.firstMatch
        if prompt.waitForExistence(timeout: 5) {
            prompt.buttons.matching(NSPredicate(format: "label MATCHES %@", "Don.t Allow")).firstMatch.tap()
        }
        XCTAssertFalse(app.staticTexts["Notifications Denied"].waitForExistence(timeout: 2), "automatic denial must not explain")

        // Opening the agents settings page with alerts on and permission denied explains.
        let settingsTab = app.tabBars.buttons["Settings"]
        let settings = settingsTab.waitForExistence(timeout: 2) ? settingsTab : app.buttons["sidebar-navigation-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let section = app.buttons["settings-section-agents"]
        let search = app.textFields["settings-search"]
        search.tap()
        search.typeText("Agents\n")
        XCTAssertTrue(section.waitForExistence(timeout: 10))
        section.tap()
        let title = app.staticTexts["Notifications Denied"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the agents settings page explains a denial")
        let open = app.buttons["notification-denied-open-settings"]
        let close = app.navigationBars["Notifications Denied"].buttons["Close"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(close.exists)
        let window = app.windows.firstMatch.frame
        // Everything on screen at once: the title not pushed above the sheet,
        // the actions not below it.
        for element in [title, open, close] {
            XCTAssertTrue(element.isHittable, "\(element.label) is not reachable: \(element.frame)")
            XCTAssertGreaterThanOrEqual(element.frame.minY, window.minY - 0.5, "\(element.label) runs off the top: \(element.frame)")
            XCTAssertLessThanOrEqual(element.frame.maxY, window.maxY + 0.5, "\(element.label) runs off the bottom: \(element.frame)")
            XCTAssertLessThanOrEqual(element.frame.maxX, window.maxX + 0.5, "\(element.label) spills out: \(element.frame)")
        }
        // Both actions are system bar buttons (36 pt glass on iOS 26), so
        // UIKit owns their size and hit area; check they sit in the bar.
        let bar = app.navigationBars["Notifications Denied"]
        XCTAssertGreaterThanOrEqual(bar.frame.height, 44)
        for button in [open, close] {
            XCTAssertTrue(bar.frame.insetBy(dx: -0.5, dy: -0.5).contains(button.frame), "\(button.label) \(button.frame) is not in the bar \(bar.frame)")
        }
        let sheet = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sheet.name = "notification-denial-sheet-ax5"; sheet.lifetime = .keepAlways; add(sheet)

        // The full-height native sheet scrolls the explanation below its toolbar.
        let detail = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Tessera can")).firstMatch
        XCTAssertTrue(detail.exists, "the explanation is on the sheet")
        let messageScroll = app.scrollViews.firstMatch
        XCTAssertTrue(messageScroll.exists)
        for _ in 0..<6 where detail.frame.maxY > messageScroll.frame.maxY + 0.5 {
            messageScroll.swipeUp(velocity: .slow)
        }
        XCTAssertLessThanOrEqual(detail.frame.maxY, messageScroll.frame.maxY + 0.5,
                                "the message's last line remains reachable")
        let scrolled = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        scrolled.name = "notification-denial-sheet-ax5-scrolled"; scrolled.lifetime = .keepAlways; add(scrolled)

        // The button opens Settings. Which page is a device check: the iOS 27.0
        // simulator opens Settings' root for both openSettingsURLString and
        // openNotificationSettingsURLString, so only record where it landed.
        open.tap()
        let preferences = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(preferences.wait(for: .runningForeground, timeout: 10), "open settings opens Settings")
        let destination = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        destination.name = "notification-denial-open-settings-destination"; destination.lifetime = .keepAlways; add(destination)
        preferences.terminate()
    }

}
