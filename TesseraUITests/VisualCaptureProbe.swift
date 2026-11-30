import XCTest
import UIKit

/// Input-only driver for visual evidence capture. Verification deliberately
/// stays outside XCUITest because SwiftTerm's CAMetalLayer is black in
/// XCUIScreenshot; the integration runner records with simctl and submits all
/// visual cases to one aggregate reviewer.
final class VisualCaptureProbe: XCTestCase {
    /// The milestone a lane acknowledges to release holdForExternalCapture.
    private var lastMarker: String?
    /// The floating session bar's bottom, measured once (see sessionBarBottom).
    private var measuredSessionBarBottom: CGFloat??

    func testSplitBatchPresentation() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SPLIT_BATCH_HARNESS"] = "1"
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        let status = app.staticTexts["split-batch-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        let split = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "after split | panes=2 | focus=%6"),
            object: status
        )
        XCTAssertEqual(XCTWaiter.wait(for: [split], timeout: 15), .completed)
        print("TESSERA_SPLIT_CAPTURE split")
        let returned = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "returned to split | panes=2 | focus=%6"),
            object: status
        )
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 15), .completed)
        print("TESSERA_SPLIT_CAPTURE returned")
        sleep(5) // External simctl captures the actual terminal layers.
    }

    /// Runner-owned simulator setup only. Never launches an app or host.
    func testSetPrivatePaintSimulatorLandscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertEqual(XCUIDevice.shared.orientation, .landscapeLeft)
    }

    func testBoundedIngestionWindowKeepsHistoryWhileHeadAdvances() throws {
        try exerciseBoundedIngestionWindow(phone: false)
    }

    func testBoundedIngestionWindowOnPhone() throws {
        try exerciseBoundedIngestionWindow(phone: true)
    }

    // The portrait iPhone edge swipe runs on real simulator HID touches in
    // scripts/uitest/run-agent-edge-swipe.sh: on a phone, XCUITest's
    // synthesized drag is coalesced while the live transcript lays out, and
    // the pop it starts cancels although a finger's completes.

    /// A full-width landscape iPad uses two columns and has no stack to pop.
    /// The existing 390pt compact harness exercises its narrow-window stack.
    func testAgentThreadEdgeSwipeOnCompactIPad() throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("landscape iPad probe") }
        XCUIDevice.shared.orientation = .landscapeLeft
        try exerciseAgentThreadEdgeSwipe(scene: "compact", rowID: "claude-thread-visual", code: false)
    }

    private func exerciseAgentThreadEdgeSwipe(scene: String, rowID: String, code: Bool) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = scene
        if scene == "ingestionWindow" {
            app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RICH"] = "1"
        }
        if code {
            app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentEdgeSwipeCodeFixture()
        }
        app.launch()
        defer { app.terminate() }
        let row = app.buttons["agent-center-v2-thread-\(rowID)"]
        let detail = app.descendants(matching: .any)["agent-center-v2-thread-detail"]
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        // Header-height swipes are checked with real HID touches instead: a synthesized
        // XCUITest drag there intermittently cancels the pop that a finger completes
        // (a windowed iPad also moves the window from its top band).
        let heights = ["transcript", "above-composer"]
        for height in heights {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: row)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed, "\(scene): list row must be tappable")
            row.tap()
            XCTAssertTrue(detail.waitForExistence(timeout: 10))
            XCTAssertTrue(transcript.waitForExistence(timeout: 15))
            // Let the opened transcript finish its first layout: synthesized drags that
            // land during it are coalesced on the simulator and the pop cancels.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "transcript settles")], timeout: 1)
            let viewport = transcript.frame
            let y: CGFloat
            switch height {
            case "header":
                let bar = app.navigationBars.firstMatch
                XCTAssertTrue(bar.exists)
                y = bar.frame.maxY - 16
            case "transcript" where code:
                let source = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "edgeSwipeCode")).firstMatch
                XCTAssertTrue(source.waitForExistence(timeout: 10), "transcript fixture must render the wide code scroller")
                // A shorter phone can clip the code block above the chat tail.
                for _ in 0..<6 {
                    if source.isHittable { break }
                    transcript.swipeDown()
                }
                XCTAssertTrue(source.isHittable, "the swipe must cross visible code, not an offscreen row")
                y = source.frame.midY
                XCTAssertGreaterThan(y, viewport.minY)
                XCTAssertLessThan(y, viewport.maxY)
            case "above-composer":
                let composer = app.textViews["agent-center-v2-composer"]
                // The compact degraded fixture has a composer-unavailable dock.
                y = composer.exists ? composer.frame.minY - 8 : viewport.maxY - 8
            default:
                y = viewport.midY
            }
            let before = XCTAttachment(screenshot: app.screenshot())
            before.name = "agent-edge-\(scene)-\(height)-before"; before.lifetime = .keepAlways; add(before)
            let dy = (y - app.frame.minY) / app.frame.height
            // Start a few points inside the edge, as a finger does: a synthesized touch at
            // exactly x = 0 begins the pop and then cancels it on the simulator. A fast
            // synthesized drag is coalesced on a loaded simulator and its pop cancels, so
            // drag at a moderate speed and rest before lifting: the pop then completes on
            // position (three quarters across), independent of release velocity.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.0, dy: dy))
                .withOffset(CGVector(dx: 6, dy: 0)).press(
                forDuration: 0.05,
                thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: dy)),
                withVelocity: XCUIGestureVelocity(rawValue: 700), thenHoldForDuration: 0.2)
            let popped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: detail)
            XCTAssertEqual(XCTWaiter.wait(for: [popped], timeout: 10), .completed,
                "\(scene) / \(height): edge swipe must pop the thread")
            let list = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: row)
            XCTAssertEqual(XCTWaiter.wait(for: [list], timeout: 10), .completed,
                "\(scene) / \(height): the same thread row must return")
            let after = XCTAttachment(screenshot: app.screenshot())
            after.name = "agent-edge-\(scene)-\(height)-after"; after.lifetime = .keepAlways; add(after)
        }
    }

    /// Uses the existing host-free transcript hook; no iOS app code changes.
    private func agentEdgeSwipeCodeFixture() throws -> String {
        let threadID: [String: Any] = ["hostID": "A11CE000-0000-4000-8000-000000000001",
                                      "providerID": ["rawValue": "claude"], "providerSessionID": "edge-swipe-wide-code"]
        let summary: [String: Any] = [
            "id": threadID, "title": "Edge swipe code fixture", "titleProvenance": 3,
            "providerName": "claude", "hostDisplayLabel": "fixture", "permissionMode": "defaultMode",
            "status": "idle", "attention": "none", "lastActivitySequence": 1,
            "cost": [:], "context": [:], "queuedMessageCount": 0, "isFork": false,
            "availability": ["content": true, "status": true, "actions": true, "spawn": false, "fork": false, "search": false],
        ]
        let source = "let edgeSwipeCode = \"" + String(repeating: "wide-code-column-", count: 24) + "\""
        let markdown = "A horizontal code scroller must yield to an edge pop.\n\n```swift\n" + source + "\n```"
        let thread: [String: Any] = [
            "version": 1, "summary": summary,
            "messages": [["recordID": "edge-code", "role": "assistant", "blocks": [["text": ["_0": markdown]]]]],
            "turns": [], "activity": [], "changes": ["authoritativeTotals": [:], "edits": []],
            "hasMore": false, "deliveryGeneration": 0,
            "binding": ["liveSessionID": "A11CE000-0000-4000-8000-000000000002", "carrierGeneration": 3,
                        "incarnation": ["rawValue": "fixture-1"], "transport": "sshTmux", "tmuxSession": "dev",
                        "windowID": "2", "paneID": "%10", "agentPID": 1234, "capabilities": 23],
        ]
        return try JSONSerialization.data(withJSONObject: ["thread": thread]).base64EncodedString()
    }

    func testSmallOlderPanHoldsTheBubbleWithStaticHead() throws { try exerciseHeldBubble("static") }
    func testSmallOlderPanHoldsTheBubbleAcrossHeadUpdates() throws { try exerciseHeldBubble("grow") }
    func testStationaryTouchOnFollowerDuringHeadUpdates() throws { try exerciseHeldBubble("hold") }

    private static let heldDragDistance: CGFloat = 44

    private func exerciseHeldBubble(_ mode: String) throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("landscape iPad") }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RECORDS"] = "1200"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RICH"] = "1"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_HELD"] = mode
        if ProcessInfo.processInfo.environment["TESSERA_AGENT_WINDOW_LEGACY_ANCHOR"] == "1" {
            app.launchEnvironment["TESSERA_AGENT_WINDOW_LEGACY_ANCHOR"] = "1"
        }
        app.launchEnvironment["TESSERA_AGENT_RENDERED_COST"] = "4200"
        app.launchEnvironment["TESSERA_AGENT_RENDERED_CHUNK_COST"] = "2000"
        app.launchEnvironment["TESSERA_AGENT_SCROLL_TRACE"] = "1"
        app.launchArguments += ["-Diagnostics.VerboseEnabled", "YES"]
        defer { app.terminate() }
        let marker = app.staticTexts["Held reader marker"].firstMatch
        let returnButton = app.buttons["agent-center-v2-return-to-latest"]
        let state = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")).firstMatch
        var fields: [String] = []
        var held: Substring = ""
        var samples: [Substring] = []
        for attempt in 1...3 {
            app.launch()
            XCTAssertTrue(marker.waitForExistence(timeout: 15))
            XCTAssertTrue(marker.isHittable)
            XCTAssertFalse(returnButton.exists)
            if mode == "hold" {
                // The gutter at the bubble's height avoids beginning text selection.
                let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
                let point = app.coordinate(withNormalizedOffset: .zero).withOffset(
                    CGVector(dx: transcript.frame.minX + 6, dy: marker.frame.midY))
                point.press(forDuration: 2.5)
            } else {
                // UIScrollView's pan consumes ~17.5 pt before it scrolls. A 20 pt
                // drag left 2.5 pt (or, with batched synthetic moves, none: no
                // scroll, no prepend), so drag well past the threshold.
                let point = marker.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: Self.heldDragDistance)),
                            withVelocity: .slow, thenHoldForDuration: 2.5)
            }

            // The probe publishes on the first frame after the finger lifts.
            let published = expectation(for: NSPredicate(format: "NOT (identifier CONTAINS %@)", "held=pending"), evaluatedWith: state)
            wait(for: [published], timeout: 5)
            fields = state.identifier.components(separatedBy: ";")
            held = try XCTUnwrap(fields.first { $0.hasPrefix("held=") }).dropFirst(5)
            samples = held.split(separator: ",")
            guard samples.count == 7 else { return XCTFail("\(mode) held witness: \(held)") }
            // A loaded simulator can deliver the whole synthesized drag before
            // the pan begins (seen on cold first launches): the transcript never
            // scrolls, so nothing is revealed and there is nothing to hold. Only
            // that precondition is retried; every assertion below fails at once.
            let unmoved = mode != "hold" && Int(samples[2]) == 0 && (Double(samples[1]) ?? .infinity) < 4
            guard unmoved, attempt < 3 else { break }
            print("held \(mode): attempt \(attempt) never scrolled (held=\(held)); relaunching")
            app.terminate()
        }
        XCTAssertGreaterThan(try XCTUnwrap(Int(samples[0])), 10)
        let prepends = try XCTUnwrap(Int(samples[2]))
        if mode == "hold" {
            XCTAssertEqual(prepends, 0)
        } else {
            XCTAssertGreaterThan(prepends, 0, "The drag must actually prepend a retained chunk")
        }
        XCTAssertEqual(try XCTUnwrap(Int(samples[3])), mode == "static" ? 0 : 2, "Head reads must land during the contact")
        // An uncompensated prepended chunk moves the bubble hundreds of
        // points with the drag; an over-correction moves it against the
        // drag, which the absolute peak would partly cancel. The drag itself
        // moves it down by what the pan's threshold leaves (~26 of 44 pt).
        let low = try XCTUnwrap(Double(samples[4])), high = try XCTUnwrap(Double(samples[5]))
        if mode == "hold" {
            XCTAssertLessThan(try XCTUnwrap(Double(samples[1])), 4, "hold: a resting finger moves nothing")
        } else {
            XCTAssertGreaterThan(low, -16, "\(mode): the bubble moved against the drag (\(held))")
            XCTAssertLessThan(high, Double(Self.heldDragDistance) + 16, "\(mode): the bubble outran the drag (\(held))")
        }
        XCTAssertEqual(try XCTUnwrap(Int(samples[6])), 0, "\(mode): an older reveal gave up waiting for the anchor keeper")
        XCTAssertEqual(returnButton.exists, mode != "hold")
        // The synthesized lift coasts with the pan's last velocity (a simulator
        // artifact), which can carry the marker beneath the floating composer or
        // the return button, or just past the transcript's edge (a loaded Mac
        // coasted it 35 pt below). Displacement under the finger is measured
        // above, during contact; here the bubble must only stay loaded and near
        // the reading position, not be thrown a page or more away.
        let transcriptFrame = app.scrollViews["agent-center-v2-transcript"].firstMatch.frame
        XCTAssertTrue(marker.exists && marker.frame.intersects(transcriptFrame.insetBy(dx: 0, dy: -transcriptFrame.height / 2)),
                      "\(mode): the held bubble left the transcript: \(marker.frame) vs \(transcriptFrame)")
        XCTAssertTrue(fields.contains("tail=fixture-record-\(mode == "static" ? 1199 : 1202)"))
        XCTAssertTrue(fields.contains("rejected=0"))
    }

    func testChatFollowsSameRecordGrowth() throws { try exerciseChatFollow(phone: false) }
    func testChatFollowsSameRecordGrowthOnPhone() throws { try exerciseChatFollow(phone: true) }
    func testShortTranscriptSitsAtTheEndAndFillsFromHistory() throws { try exerciseShortTranscript(phone: false) }
    func testShortTranscriptSitsAtTheEndAndFillsFromHistoryOnPhone() throws { try exerciseShortTranscript(phone: true) }
    func testFollowerKeepsTheNewestRowsWhenARevisionSplitsItsRolledHead() throws { try exerciseHeadSplit(phone: false) }
    func testFollowerKeepsTheNewestRowsWhenARevisionSplitsItsRolledHeadOnPhone() throws { try exerciseHeadSplit(phone: true) }
    func testReadProgressNeverShiftsAShownTranscript() throws { try exerciseReadProgressPulses(phone: false) }
    func testReadProgressNeverShiftsAShownTranscriptOnPhone() throws { try exerciseReadProgressPulses(phone: true) }
    func testSearchLandingStartsATallMatchAtItsTop() throws { try exerciseTallSearchLanding(phone: false) }
    func testSearchLandingStartsATallMatchAtItsTopOnPhone() throws { try exerciseTallSearchLanding(phone: true) }

    /// The regular shell's sidebar over Artifacts, Agents and Settings in
    /// each chrome material. Liquid Glass floats untinted over the page, which
    /// runs on beneath it; frosted and solid sit beside it. The fixtures keep
    /// their own appearance, so run once per simulator appearance (`simctl ui
    /// appearance`) and name it with TESSERA_SIDEBAR_APPEARANCE.
    func testShellSidebarOverPagesOnIPad() throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad shell") }
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .landscapeLeft
        let appearance = ProcessInfo.processInfo.environment["TESSERA_SIDEBAR_APPEARANCE"] ?? "light"
        for material in ["liquidGlass", "frosted", "solid"] {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_READING_PLACE_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = material
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launch()
            func shot(_ page: String) {
                sleep(2)
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "shell-sidebar-\(material)-\(appearance)-\(page)"
                shot.lifetime = .keepAlways; add(shot)
            }
            XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20))
            shot("artifacts")
            for (section, page) in [("agents", "agents"), ("settings", "settings")] {
                let button = app.buttons[section == "agents" ? "agent-sidebar-row" : "sidebar-navigation-\(section)"]
                XCTAssertTrue(button.waitForExistence(timeout: 5), section)
                if button.exists { button.tap(); shot(page) }
            }
            app.terminate()
        }
    }

    func testAgentCenterTopStripOnIPad() throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad shell") }
        guard #available(iOS 26, *) else { throw XCTSkip("Requires iPadOS 26 or later") }
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .landscapeLeft

        var handledPermission = false
        for material in ["liquidGlass", "frosted", "solid"] {
            let app = launchAgentStripFixture(material: material, textSize: .large)
            defer { app.terminate() }
            guard openAgentStripFixture(app, phase: material) else { continue }
            if !handledPermission {
                dismissAgentNotificationPermission()
                handledPermission = true
            }
            let title = app.staticTexts["agent-center-v2-title-status"].firstMatch
            guard title.waitForExistence(timeout: 8) else { XCTFail("Missing Agents strip in \(material)"); continue }

            XCTAssertNoThrow(try checkAgentStripGeometry(app, material: material, sidebarShown: true))
            app.buttons["Hide Sidebar"].firstMatch.tap()
            let reveal = app.buttons["agent-center-show-sidebar"].firstMatch
            guard reveal.waitForExistence(timeout: 5) else { XCTFail("Missing Show Sidebar in \(material)"); continue }
            XCTAssertNoThrow(try checkAgentStripGeometry(app, material: material, sidebarShown: false))

            if material == "frosted" {
                reveal.tap()
                guard reveal.waitForNonExistence(timeout: 5) else { XCTFail("Sidebar did not reopen"); continue }
                checkAgentStripSearchPersistence(app)
            }
        }
        checkAgentStripAccessibilitySizes()
    }

    private func agentStripSnapshot(_ app: XCUIApplication) throws -> (bounds: CGRect, elements: [XCUIElementSnapshot]) {
        let window = try app.windows.firstMatch.snapshot()
        var elements: [XCUIElementSnapshot] = []
        func append(_ node: XCUIElementSnapshot) {
            elements.append(node)
            node.children.forEach(append)
        }
        window.children.forEach(append)
        return (window.frame, elements)
    }

    private func checkAgentStripGeometry(_ app: XCUIApplication, material: String, sidebarShown: Bool) throws {
        let phase = "\(material), sidebar \(sidebarShown ? "shown" : "collapsed")"
        // Read one committed AX tree for the state. Individual queries rebuild
        // the transcript's tree for each frame, label, and existence check.
        let (bounds, elements) = try agentStripSnapshot(app)
        func named(_ identifier: String) -> XCUIElementSnapshot? {
            elements.first { $0.identifier == identifier && !$0.frame.isEmpty }
        }
        let listTitle = try XCTUnwrap(named("agent-center-v2-list-title"), phase)
        let threadTitle = try XCTUnwrap(named("agent-center-v2-title-status"), phase)
        let centerline = listTitle.frame.midY
        let titleFont = UIFont.systemFont(ofSize: 17, weight: .bold)
        XCTAssertEqual(centerline - bounds.minY, 32, accuracy: 1, phase)
        XCTAssertEqual(listTitle.frame.height, titleFont.lineHeight, accuracy: 0.75, phase)
        XCTAssertEqual(threadTitle.frame.midY, centerline, accuracy: 1, phase)
        XCTAssertEqual(threadTitle.frame.height, listTitle.frame.height, accuracy: 1, phase)
        XCTAssertNil(named("OverflowBarButtonItem"), "System overflow replaced the list actions in \(phase)")

        @discardableResult
        func checkControl(_ identifier: String) throws -> CGRect {
            let button = elements.first { $0.identifier == identifier && $0.elementType == .button && !$0.frame.isEmpty }
            let control = try XCTUnwrap(button ?? named(identifier), "\(identifier) must stay visible in \(phase)")
            let frame = control.frame
            XCTAssertTrue(control.isEnabled && bounds.contains(frame), "\(identifier), \(phase)")
            XCTAssertEqual(frame.width, 44, accuracy: 0.5, "\(identifier), \(phase)")
            XCTAssertEqual(frame.height, 44, accuracy: 0.5, "\(identifier), \(phase)")
            XCTAssertEqual(frame.midY, centerline, accuracy: 1, "\(identifier), \(phase)")
            return frame
        }

        func checkCapsule(_ identifier: String, controls: [String]) throws -> CGRect {
            let frames = try controls.map(checkControl)
            for (left, right) in zip(frames, frames.dropFirst()) {
                XCTAssertEqual(left.maxX, right.minX, accuracy: 0.5, "\(identifier), \(phase)")
            }
            let capsule = named(identifier)?.frame ?? frames.reduce(CGRect.null) { $0.union($1) }
            XCTAssertEqual(capsule.height, 44, accuracy: 0.5, "\(identifier), \(phase)")
            XCTAssertEqual(capsule.width, 44 * CGFloat(controls.count), accuracy: 0.5, "\(identifier), \(phase)")
            XCTAssertEqual(capsule.midY, centerline, accuracy: 1, "\(identifier), \(phase)")
            return frames[frames.count - 1]
        }

        let listMore = try checkCapsule("agent-center-v2-list-actions",
            controls: ["agent-center-v2-group-threads", "agent-center-v2-new", "agent-center-v2-list-more"])
        let threadMore = try checkCapsule("agent-center-v2-thread-actions",
            controls: ["agent-center-v2-open-terminal", "agent-center-v2-more"])
        let wordmark = named("session-sidebar-wordmark")
            ?? elements.first { $0.elementType == .staticText && $0.label == "Tessera" && !$0.frame.isEmpty }
        if sidebarShown {
            let wordmark = try XCTUnwrap(wordmark, phase)
            checkAgentStripWordmark(wordmark, font: titleFont, center: centerline, phase: phase)
            XCTAssertNil(named("agent-center-show-sidebar"), phase)
        } else {
            try checkControl("agent-center-show-sidebar")
            XCTAssertNil(wordmark, phase)
        }

        let shot = XCUIScreen.main.screenshot()
        if sidebarShown {
            XCTAssertEqual(named("agent-center-v2-search")?.elementType, .searchField, phase)
            let strip = XCTAttachment(screenshot: shot)
            strip.name = "agent-strip-search-dark-\(material)"
            strip.lifetime = .keepAlways
            add(strip)
        }
        try checkStripMoreGlyphs(shot, screenBounds: bounds, listMore: listMore, threadMore: threadMore, phase: phase)
    }

    private func launchAgentStripFixture(material: String, textSize: UIContentSizeCategory) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_READING_PLACE_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = material
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-tessera.pref.mode", "dark",
                                "-UIPreferredContentSizeCategoryName", textSize.rawValue]
        app.launch()
        return app
    }

    private func openAgentStripFixture(_ app: XCUIApplication, phase: String) -> Bool {
        let agents = app.buttons["agent-sidebar-row"]
        guard agents.waitForExistence(timeout: 10) else {
            XCTFail("Missing Agents sidebar row in \(phase)")
            return false
        }
        agents.tap()
        return true
    }

    private func checkAgentStripAccessibilitySizes() {
        let sizes: [UIContentSizeCategory] = [.accessibilityMedium, .accessibilityExtraExtraExtraLarge]
        for size in sizes {
            let app = launchAgentStripFixture(material: "solid", textSize: size)
            defer { app.terminate() }
            let phase = size.rawValue
            guard openAgentStripFixture(app, phase: phase) else { continue }
            guard app.staticTexts["agent-center-v2-title-status"].firstMatch.waitForExistence(timeout: 8),
                  let (_, elements) = try? agentStripSnapshot(app) else {
                XCTFail("Missing accessibility strip in \(phase)")
                continue
            }
            func frame(_ identifier: String) -> CGRect? {
                elements.first { $0.identifier == identifier && !$0.frame.isEmpty }?.frame
            }
            guard let sidebarControl = elements.first(where: { $0.elementType == .button && $0.label == "Hide Sidebar" })?.frame,
                  let listControl = frame("agent-center-v2-group-threads"),
                  let threadControl = frame("agent-center-v2-open-terminal"),
                  let listTitle = frame("agent-center-v2-list-title"),
                  let threadTitle = frame("agent-center-v2-title-status"),
                  let wordmark = elements.first(where: { $0.identifier == "session-sidebar-wordmark" && !$0.frame.isEmpty }) else {
                XCTFail("Missing accessibility strip geometry in \(phase)")
                continue
            }
            let traits = UITraitCollection(preferredContentSizeCategory: size)
            let points = UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traits)
            let font = UIFont.systemFont(ofSize: points, weight: .bold)
            let center = listControl.midY
            XCTAssertEqual(threadControl.midY, center, accuracy: 1, phase)
            for title in [listTitle, threadTitle] {
                XCTAssertGreaterThanOrEqual(title.height, font.lineHeight - 1, phase)
                XCTAssertEqual(title.minY + font.lineHeight / 2, center, accuracy: 1.5, phase)
            }
            checkAgentStripWordmark(wordmark, font: font, center: center, phase: phase)
            XCTAssertEqual(sidebarControl.width, 44, accuracy: 0.5, phase)
            XCTAssertEqual(sidebarControl.height, 44, accuracy: 0.5, phase)
            if sidebarControl.midY <= wordmark.frame.maxY {
                XCTAssertEqual(sidebarControl.midY, center, accuracy: 1, phase)
            } else {
                XCTAssertGreaterThanOrEqual(sidebarControl.minY, wordmark.frame.maxY, phase)
            }
        }
    }

    private func checkAgentStripWordmark(_ wordmark: XCUIElementSnapshot, font: UIFont, center: CGFloat, phase: String) {
        XCTAssertEqual(wordmark.label, "Tessera", phase)
        let intrinsicWidth = ("Tessera" as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThanOrEqual(wordmark.frame.width, intrinsicWidth - 1, "Full wordmark in \(phase)")
        XCTAssertEqual(wordmark.frame.height, font.lineHeight, accuracy: 1.5, phase)
        XCTAssertEqual(wordmark.frame.midY, center, accuracy: 1, phase)
    }

    private func checkAgentStripSearchPersistence(_ app: XCUIApplication) {
        let search = app.searchFields["agent-center-v2-search"].firstMatch
        guard search.waitForExistence(timeout: 5) else { XCTFail("Missing native search field"); return }
        XCTAssertEqual(search.label, "Search all transcripts")
        let query = "strip fixture"
        search.tap()
        search.typeText(query)
        XCTAssertEqual(search.value as? String, query)

        let hide = app.buttons["Hide Sidebar"].firstMatch
        hide.tap()
        let reveal = app.buttons["agent-center-show-sidebar"].firstMatch
        guard reveal.waitForExistence(timeout: 5) else { XCTFail("Missing sidebar reveal during search"); return }
        XCTAssertEqual(search.value as? String, query)
        reveal.tap()
        XCTAssertTrue(reveal.waitForNonExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, query)

        let artifacts = app.buttons["sidebar-navigation-artifacts"].firstMatch
        guard artifacts.isHittable else { XCTFail("Search keyboard obstructed Artifacts navigation"); return }
        artifacts.tap()
        guard app.buttons["artifacts-address"].firstMatch.waitForExistence(timeout: 8) else {
            XCTFail("Artifact browser did not open from an active Agents search")
            return
        }
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        guard openAgentStripFixture(app, phase: "search remount") else { return }
        guard search.waitForExistence(timeout: 5) else { XCTFail("Search field did not remount"); return }
        XCTAssertEqual(search.value as? String, query)

        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .landscapeLeft }
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.frame.height > app.frame.width
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 8), .completed)
        XCTAssertEqual(search.value as? String, query)
        search.tap()
        let cancel = app.buttons["agent-center-v2-search-cancel"].firstMatch
        guard cancel.waitForExistence(timeout: 5) else { XCTFail("Missing search Cancel button"); return }
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        let value = search.value as? String
        XCTAssertTrue(value == nil || value == "" || value == "Search all transcripts", "Cancel must clear the query")
    }

    /// Compare the same symbol on both capsules. The surrounding glass can
    /// differ in brightness, so sample each row against its own background.
    private func checkStripMoreGlyphs(_ shot: XCUIScreenshot, screenBounds: CGRect,
                                      listMore: CGRect, threadMore: CGRect, phase: String) throws {
        let columns = -28...28, rows = -12...12
        let points = [listMore, threadMore].flatMap { frame in
            rows.flatMap { y in columns.map { x in
                CGPoint(x: frame.midX + CGFloat(x) / 2, y: frame.midY + CGFloat(y) / 2)
            } }
        }
        let pixels = try threadBottomEdgePixels(shot, screenBounds: screenBounds, points: points)
        let luma = pixels.map { ($0[0] + $0[1] + $0[2]) / 3 }
        let sampleCount = columns.count * rows.count

        func ink(start: Int) throws -> (width: CGFloat, height: CGFloat, samples: Int) {
            var bounds = CGRect.null
            var samples = 0
            for row in 0..<rows.count {
                let lineStart = start + row * columns.count
                let background = (luma[lineStart] + luma[lineStart + columns.count - 1]) / 2
                for column in 1..<(columns.count - 1) where abs(luma[lineStart + column] - background) > 26 {
                    bounds = bounds.union(CGRect(x: CGFloat(column) / 2, y: CGFloat(row) / 2, width: 0.5, height: 0.5))
                    samples += 1
                }
            }
            _ = try XCTUnwrap(bounds.isNull ? nil : bounds, "Missing ellipsis pixels in \(phase)")
            return (bounds.width, bounds.height, samples)
        }

        let list = try ink(start: 0)
        let thread = try ink(start: sampleCount)
        XCTAssertEqual(list.width, thread.width, accuracy: 1, "Ellipsis width in \(phase)")
        XCTAssertEqual(list.height, thread.height, accuracy: 1, "Ellipsis height in \(phase)")
        XCTAssertEqual(Double(list.samples), Double(thread.samples), accuracy: max(16, Double(thread.samples) * 0.2),
                       "Ellipsis stroke coverage in \(phase)")
    }

    func testAgentCenterTopStripClearsPromptNavigatorOnIPad() throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad prompt fixture") }
        guard #available(iOS 26, *) else { throw XCTSkip("Requires iPadOS 26 or later") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "prompts"
        app.launch()
        defer { app.terminate() }

        let header = app.descendants(matching: .any)["agent-center-v2-thread-chrome"].firstMatch
        let prompts = app.buttons["agent-prompt-bar-list"]
        XCTAssertTrue(header.waitForExistence(timeout: 8))
        XCTAssertTrue(prompts.waitForExistence(timeout: 8))
        XCTAssertTrue(prompts.isHittable)
        XCTAssertLessThanOrEqual(header.frame.maxY, prompts.frame.minY + 1)
        XCTAssertTrue(app.scrollViews["agent-center-v2-transcript"].firstMatch.waitForExistence(timeout: 8))
    }

    /// Native-polish tour: every redesigned surface reachable without a host
    /// (sidebar, Agents, a thread, each Settings page; iPhone tabs), for the
    /// aggregate visual review. Run once per simulator appearance; materials
    /// come from TESSERA_TOUR_MATERIALS (comma list, default Liquid Glass).
    func testNativePolishTour() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = true
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        // Earlier probes can leave a phone on its side; the tour reads upright.
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let environment = ProcessInfo.processInfo.environment
        let appearance = environment["TESSERA_SIDEBAR_APPEARANCE"] ?? "dark"
        let materials = (environment["TESSERA_TOUR_MATERIALS"] ?? "liquidGlass").split(separator: ",").map(String.init)
        let sections = ["appearance", "terminal", "themes", "keyboard & input", "sync & continuity", "files", "agents",
                        "security", "keys", "known-hosts", "unlimited hosts", "experimental", "diagnostics", "about"]
        for material in materials {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_READING_PLACE_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = material
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launch()
            var index = 0
            func shot(_ page: String) {
                sleep(2); index += 1
                let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                attachment.name = String(format: "tour-%@-%@-%@-%02d-%@", pad ? "ipad" : "iphone", material, appearance, index, page)
                attachment.lifetime = .keepAlways; add(attachment)
            }
            func tapIfPresent(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 5) -> Bool {
                guard element.waitForExistence(timeout: timeout) else {
                    XCTFail("tour: \(label) not found"); return false
                }
                if !element.isHittable { for _ in 0..<6 where !element.isHittable { app.swipeUp() } }
                element.tap(); return true
            }
            sleep(4)
            shot("launch")
            let threads = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-thread-"))
            // Agent Center asks for notification permission on first use; the
            // tour's screenshots are of the app, not the system alert.
            func dismissPermissionAlert() {
                let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
                if alert.waitForExistence(timeout: 3), alert.buttons.count > 0 { alert.buttons.element(boundBy: 0).tap(); sleep(1) }
            }
            if pad {
                if tapIfPresent(app.buttons["agent-sidebar-row"], "Agents row") { dismissPermissionAlert(); shot("agents") }
                if tapIfPresent(threads.firstMatch, "first thread") { shot("thread") }
                if tapIfPresent(app.buttons["sidebar-navigation-artifacts"], "Artifacts row") { shot("artifacts") }
                if tapIfPresent(app.buttons["sidebar-navigation-settings"], "Settings gear") { shot("settings") }
                for section in sections {
                    let row = app.buttons["settings-section-\(section)"]
                    // The category list is lazy: rows below its fold are not in
                    // the accessibility tree until it scrolls to them.
                    let list = app.descendants(matching: .any)["settings-category-list"]
                    for _ in 0..<4 where !row.waitForExistence(timeout: 1.5) && list.exists { list.swipeUp() }
                    if row.waitForExistence(timeout: 3) {
                        if !row.isHittable { for _ in 0..<6 where !row.isHittable { app.swipeUp() } }
                        row.tap(); shot("settings-\(section.replacingOccurrences(of: " ", with: "-"))")
                    } else { XCTFail("tour: settings section \(section)") }
                }
                if tapIfPresent(app.buttons["settings-back-to-tessera"], "Back to Tessera") { shot("sidebar-after-settings") }
            } else {
                let tabs = app.tabBars.firstMatch
                if tapIfPresent(tabs.buttons["Agents"], "Agents tab", timeout: 10) { dismissPermissionAlert(); shot("agents") }
                // The reading-place harness reopens its thread on the Agents
                // tab; the thread list is one Back away.
                if !threads.firstMatch.waitForExistence(timeout: 3), app.navigationBars.buttons.firstMatch.exists {
                    app.navigationBars.buttons.firstMatch.tap(); sleep(1); shot("agents-list")
                }
                if tapIfPresent(threads.firstMatch, "first thread") { shot("thread") }
                if app.navigationBars.buttons.firstMatch.exists { app.navigationBars.buttons.firstMatch.tap(); sleep(1) }
                if tapIfPresent(tabs.buttons["Artifacts"], "Artifacts tab") { shot("artifacts") }
                if tapIfPresent(tabs.buttons["Settings"], "Settings tab") { shot("settings") }
                for section in sections {
                    let row = app.buttons["settings-section-\(section)"]
                    guard row.waitForExistence(timeout: 3) else { continue } // Compact hides some (Themes).
                    if !row.isHittable { for _ in 0..<6 where !row.isHittable { app.swipeUp() } }
                    row.tap(); shot("settings-\(section.replacingOccurrences(of: " ", with: "-"))")
                    let back = app.navigationBars.buttons.firstMatch
                    if back.exists { back.tap(); sleep(1) }
                }
            }
            app.terminate()
        }
    }

    func testAgentThreadChromeMaterialsOnIPad() throws { try captureAgentThreadChrome(phone: false) }
    func testAgentThreadChromeMaterialsOnPhone() throws { try captureAgentThreadChrome(phone: true) }

    func testAgentThreadPaneReachesTheScreenBottom() throws { try checkAgentThreadBottomEdge(phone: false) }
    func testAgentThreadPaneReachesTheScreenBottomOnPhone() throws { try checkAgentThreadBottomEdge(phone: true) }
    func testAgentThreadPaneReachesTheScreenBottomBesideGlassSidebar() throws {
        try checkAgentThreadBottomEdge(phone: false, shellSidebar: true)
    }

    /// The history fixture's newest message, found inside the transcript: a
    /// label predicate over the whole app snapshots every element, which a
    /// loaded simulator can't finish within XCUI's snapshot budget.
    private func newestHistoryMessage(in transcript: XCUIElement) -> XCUIElement {
        transcript.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message 179 ")).firstMatch
    }

    /// Waits until the newest message is hittable and, with `chrome`, rests
    /// above it. A failure names the clause that never held.
    private func waitForNewestMessage(_ newest: XCUIElement, above chrome: XCUIElement?, in transcript: XCUIElement,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            newest.isHittable && (chrome.map { newest.frame.maxY <= $0.frame.minY + 2 } ?? true)
        }, object: nil)
        guard XCTWaiter.wait(for: [settled], timeout: 30) != .completed else { return }
        let exists = newest.exists
        let detail = "newest exists=\(exists) hittable=\(exists && newest.isHittable) "
            + "frame=\(exists ? "\(newest.frame)" : "-") chrome=\(chrome.map { "\($0.frame)" } ?? "-") "
            + "transcript=\(transcript.exists ? "\(transcript.frame)" : "missing")"
        let tree = XCTAttachment(string: transcript.exists ? transcript.debugDescription : "transcript missing")
        tree.name = "transcript-tree"
        tree.lifetime = .keepAlways
        add(tree)
        XCTFail("The newest history message never settled above the composer: \(detail)", file: file, line: line)
    }

    /// Agent Center asks for notification permission on first use. A fresh
    /// disposable simulator shows the system alert over the capture, so a
    /// hittability or pixel check would read the dimmed alert, not the app.
    private func dismissAgentNotificationPermission() {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 3), alert.buttons.count > 0 {
            alert.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        }
    }

    private func checkAgentThreadBottomEdge(phone: Bool, shellSidebar: Bool = false) throws {
        try requireVisualCaptureRun()
        guard (UIDevice.current.userInterfaceIdiom == .phone) == phone else { throw XCTSkip("Run on the matching disposable device") }
        guard #available(iOS 26, *) else { throw XCTSkip("The material matrix requires native Liquid Glass") }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        for material in ["liquidGlass", "frosted", "solid"] {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "history"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE"] = "dark"
            app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = material
            app.launchEnvironment["TESSERA_AGENT_THREAD_CHROME_CAPTURE"] = "1"
            if shellSidebar {
                app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SHELL_SIDEBAR"] = "1"
                // The agents row is a persisted preference; an earlier test on
                // this device may have launched with Agent Center off.
                app.launchArguments += ["-tessera.pref.agentCenterEnabled", "YES"]
            }
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launch()
            defer { app.terminate() }
            dismissAgentNotificationPermission()
            let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
            if !transcript.waitForExistence(timeout: 3) {
                let row = app.buttons["agent-center-v2-thread-codex-thread-visual"]
                XCTAssertTrue(row.waitForExistence(timeout: 10))
                row.tap()
            }
            XCTAssertTrue(transcript.waitForExistence(timeout: 10))
            let tokenScheme = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-token-scheme|")).firstMatch
            XCTAssertTrue(tokenScheme.waitForExistence(timeout: 5))
            XCTAssertEqual(tokenScheme.label, "dark", "Capture must use the requested design tokens")
            let chrome = app.descendants(matching: .any)["agent-center-v2-composer-chrome"].firstMatch
            XCTAssertTrue(chrome.waitForExistence(timeout: 5))
            let newest = newestHistoryMessage(in: transcript)
            waitForNewestMessage(newest, above: chrome, in: transcript)
            XCTAssertFalse(app.keyboards.firstMatch.exists)

            let frame = chrome.frame
            // The app's frame shares the element frames' (interface-oriented) space.
            let screen = app.frame
            let container = try threadInsetMetrics(app, marker: "shell-container-insets")
            let containerBottom = try XCTUnwrap(container["bottom"])
            if shellSidebar {
                XCTAssertTrue(app.buttons["agent-sidebar-row"].exists, "Exercise the real floating SessionSidebar")
                try checkThreadInsetReadings(app, keyboardUp: false)
            }
            let screenshot = XCUIScreen.main.screenshot()
            // Keep failure evidence even if bitmap decoding or point validation fails.
            continueAfterFailure = true
            let failureCount = testRun?.failureCount ?? 0
            defer {
                continueAfterFailure = false
                if shellSidebar || (testRun?.failureCount ?? 0) > failureCount {
                    let attachment = XCTAttachment(screenshot: screenshot)
                    attachment.name = "thread-bottom-edge-\(shellSidebar ? "sidebar" : phone ? "phone" : "ipad")-\(material)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
            XCTAssertLessThan(frame.maxY + 7, screen.maxY, "The capture must include the bottom safe-area band")
            // A floating composer's frame is its capsule, with pane beneath it;
            // solid's frame is the opaque bar itself, filled with the pane colour.
            let reference = material == "solid" ? CGPoint(x: frame.minX + 0.25 * frame.width, y: frame.maxY - 3)
                : CGPoint(x: frame.midX, y: frame.maxY + 3)
            let middleY = (frame.maxY + 7 + screen.maxY) / 2
            let samples = [screen.maxY - 3, middleY].flatMap { y in
                [0.25, 0.75].map { fraction in
                    CGPoint(x: frame.minX + CGFloat(fraction) * frame.width, y: y)
                }
            }
            if shellSidebar && material != "solid" {
                // Reflect each band point back across the page's safe bottom.
                // Require the source to be INSIDE the capsule, away from its
                // rounded ends, so a passing test cannot merely sample a gap.
                for point in samples {
                    let source = CGPoint(x: point.x, y: 2 * (screen.maxY - containerBottom) - point.y)
                    XCTAssertTrue(frame.insetBy(dx: frame.width * 0.20, dy: 1).contains(source),
                                  "Band sample \(point) must reflect capsule interior \(source), chrome=\(frame)")
                }
            }
            let colors = try threadBottomEdgePixels(screenshot, screenBounds: screen, points: [reference] + samples)
            NSLog("thread-bottom-edge %@ chrome=%@ pane=%@ band=%@", material, NSCoder.string(for: frame),
                  colors[0].description, Array(colors.dropFirst()).description)
            for (index, color) in colors.dropFirst().enumerated() {
                for channel in 0..<4 {
                    XCTAssertLessThanOrEqual(abs(color[channel] - colors[0][channel]), 2,
                        "\(material) bottom sample \(samples[index]), RGBA channel \(channel): \(color) vs pane \(colors[0])")
                }
            }
            if shellSidebar {
                let top = try XCTUnwrap(container["top"])
                if top > 6 {
                    let topSamples = [screen.minY + 3, screen.minY + top / 2].flatMap { y in
                        [CGFloat(0.25), CGFloat(0.75)].map { CGPoint(x: frame.minX + $0 * frame.width, y: y) }
                    }
                    let topColors = try threadBottomEdgePixels(screenshot, screenBounds: screen, points: topSamples)
                    for color in topColors {
                        for channel in 0..<4 {
                            XCTAssertLessThanOrEqual(abs(color[channel] - colors[0][channel]), 2,
                                                     "\(material) top safe-area band must keep the pane colour: \(color)")
                        }
                    }
                } else {
                    NSLog("thread-sidebar %@ has no sampleable top safe-area band (top=%g)", material, top)
                }
                let restingGap = screen.maxY - containerBottom - frame.maxY
                app.textViews["agent-center-v2-composer"].tap()
                // A headless simulator often keeps the Mac keyboard attached. Gates
                // that set ConnectHardwareKeyboard=0 before boot require the
                // keyboard; elsewhere the keyboard checks are reported as not run.
                guard app.keyboards.firstMatch.waitForExistence(timeout: 15) else {
                    if ProcessInfo.processInfo.environment["TESSERA_REQUIRE_SOFTWARE_KEYBOARD"] == "1" {
                        XCTFail("Enable the disposable simulator's software keyboard")
                    } else {
                        NSLog("thread-sidebar %@ keyboard checks not run: no software keyboard", material)
                    }
                    continue
                }
                expectation(for: NSPredicate { _, _ in
                    guard let fields = try? self.threadInsetMetrics(app, marker: "shell-insets") else { return false }
                    return (fields["bottom"] ?? 0) > containerBottom + 1
                }, evaluatedWith: nil)
                waitForExpectations(timeout: 5)
                // Let the native keyboard finish its animation before comparing
                // the same geometry readers with and without keyboard avoidance.
                Thread.sleep(forTimeInterval: 1)
                try checkThreadInsetReadings(app, keyboardUp: true)
                let keyboard = try threadInsetMetrics(app, marker: "keyboard")
                let keyboardTop = try XCTUnwrap(keyboard["minY"])
                XCTAssertEqual(keyboardTop - chrome.frame.maxY, restingGap, accuracy: 2,
                               "Restoring container padding must not add a home-indicator gap above the keyboard")
                let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                attachment.name = "thread-sidebar-keyboard-\(material)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    private func threadInsetMetrics(_ app: XCUIApplication, marker: String) throws -> [String: CGFloat] {
        let element = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "agent-center-v2-\(marker)|")).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 5), marker)
        return element.label.split(separator: ";").reduce(into: [:]) { result, field in
            let pair = field.split(separator: "=")
            if pair.count == 2, let value = Double(pair[1]) { result[String(pair[0])] = CGFloat(value) }
        }
    }

    private func checkThreadInsetReadings(_ app: XCUIApplication, keyboardUp: Bool) throws {
        let container = try threadInsetMetrics(app, marker: "shell-container-insets")
        let shell = try threadInsetMetrics(app, marker: "shell-insets")
        let pane = try threadInsetMetrics(app, marker: "pane-insets")
        let bottom = try XCTUnwrap(container["bottom"])
        let paneBottom = try XCTUnwrap(pane["bottom"])
        XCTAssertEqual(try XCTUnwrap(pane["containerBottom"]), bottom, accuracy: 1,
                       "The pane's keyboard-free GeometryReader must retain the original container bottom")
        XCTAssertEqual(paneBottom, try XCTUnwrap(shell["bottom"]), accuracy: 1,
                       "The pane must receive the same keyboard-inclusive safe area as the shell")
        XCTAssertEqual(try XCTUnwrap(pane["top"]), try XCTUnwrap(container["top"]), accuracy: 1)
        XCTAssertEqual(paneBottom > bottom + 1, keyboardUp, "Preserve AgentThreadPaneClip's keyboard test")
        NSLog("thread-sidebar-insets keyboard=%@ container=%@ shell=%@ pane=%@",
              keyboardUp.description, container.description, shell.description, pane.description)
    }

    /// UIKit chrome is present in XCUIScreen captures; unlike terminal Metal
    /// content, these pixels can be asserted directly in the host-free test.
    private func threadBottomEdgePixels(_ screenshot: XCUIScreenshot, screenBounds: CGRect, points: [CGPoint]) throws -> [[Int]] {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn, "Decode the screenshot as RGBA8")
        // XCUIScreen captures keep the display's native portrait pixels while
        // element frames follow the interface: landscape-left puts the
        // interface's top at the image's right edge, landscape-right at its left.
        let rotated = (width > height) != (screenBounds.width > screenBounds.height)
        let orientation = XCUIDevice.shared.orientation
        if rotated {
            XCTAssertTrue(orientation == .landscapeLeft || orientation == .landscapeRight, "Unexpected rotation \(orientation.rawValue)")
        }
        let scaleX = CGFloat(width) / (rotated ? screenBounds.height : screenBounds.width)
        let scaleY = CGFloat(height) / (rotated ? screenBounds.width : screenBounds.height)
        XCTAssertEqual(scaleX, scaleY, accuracy: 0.01, "Screenshot and screen bounds must describe the same display")
        return try points.map { point in
            let px = point.x - screenBounds.minX, py = point.y - screenBounds.minY
            let image: CGPoint
            if !rotated {
                image = CGPoint(x: px, y: py)
            } else if orientation == .landscapeRight {
                image = CGPoint(x: py, y: screenBounds.width - px)
            } else {
                image = CGPoint(x: screenBounds.height - py, y: px)
            }
            let x = Int((image.x * scaleX).rounded(.down))
            let y = Int((image.y * scaleY).rounded(.down))
            let offset = try XCTUnwrap((0..<width).contains(x) && (0..<height).contains(y) ? (y * width + x) * 4 : nil,
                                      "Sample must lie inside the screen: \(point)")
            return (0..<4).map { Int(pixels[offset + $0]) }
        }
    }

    /// Twelve appearance/device combinations, plus all six phone cases with
    /// the software keyboard up. Translucent modes extend the scroll frame
    /// beneath the top chrome; resting rows stay in the clear reading region.
    /// Review the retained screenshots together, including solid's opaque bands.
    private func captureAgentThreadChrome(phone: Bool) throws {
        try requireVisualCaptureRun()
        guard (UIDevice.current.userInterfaceIdiom == .phone) == phone else { throw XCTSkip("Run on the matching disposable device") }
        guard #available(iOS 26, *) else { throw XCTSkip("The material matrix requires native Liquid Glass") }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        for material in ["liquidGlass", "frosted", "solid"] {
            for appearance in ["light", "dark"] {
                let app = XCUIApplication()
                app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
                app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "history"
                app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE"] = appearance
                app.launchEnvironment["TESSERA_DEBUG_CHROME_MATERIAL"] = material
                app.launchEnvironment["TESSERA_AGENT_THREAD_CHROME_CAPTURE"] = "1"
                app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
                app.launch()
                defer { app.terminate() }
                dismissAgentNotificationPermission()
                let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
                if !transcript.waitForExistence(timeout: 3) {
                    let row = app.buttons["agent-center-v2-thread-codex-thread-visual"]
                    XCTAssertTrue(row.waitForExistence(timeout: 10))
                    row.tap()
                }
                XCTAssertTrue(transcript.waitForExistence(timeout: 10))
                let tokenScheme = app.descendants(matching: .any).matching(
                    NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-token-scheme|")).firstMatch
                XCTAssertTrue(tokenScheme.waitForExistence(timeout: 5))
                XCTAssertEqual(tokenScheme.label, appearance, "Capture must use the requested design tokens")
                let topChrome = phone ? app.navigationBars.firstMatch
                    : app.descendants(matching: .any)["agent-center-v2-thread-chrome"].firstMatch
                XCTAssertTrue(topChrome.exists)
                let readingTop = topChrome.frame.maxY
                if material == "solid" {
                    // The phone's native scroll frame extends beneath the opaque
                    // navigation bar (SwiftUI safe-area expansion); the resting-row
                    // checks below cover its reading region.
                    if !phone { XCTAssertGreaterThanOrEqual(transcript.frame.minY, readingTop - 2) }
                } else {
                    XCTAssertLessThanOrEqual(transcript.frame.minY, topChrome.frame.minY + 2)
                }
                if phone {
                    let band = app.descendants(matching: .any)["agent-center-v2-navigation-chrome"].firstMatch
                    XCTAssertEqual(band.exists, material == "frosted")
                }
                let composer = app.textViews["agent-center-v2-composer"]
                let chrome = app.descendants(matching: .any)["agent-center-v2-composer-chrome"].firstMatch
                XCTAssertTrue(composer.waitForExistence(timeout: 5))
                XCTAssertTrue(chrome.exists)
                let newest = newestHistoryMessage(in: app.scrollViews["agent-center-v2-transcript"].firstMatch)
                waitForNewestMessage(newest, above: nil, in: app.scrollViews["agent-center-v2-transcript"].firstMatch)
                XCTAssertLessThanOrEqual(newest.frame.maxY, chrome.frame.minY + 2)
                XCTAssertGreaterThanOrEqual(newest.frame.minY, readingTop - 2)
                // Stay inside the retained page: no delayed prepend is needed
                // for pixels both above and below this middle reading region.
                let middle = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message 120 ")).firstMatch
                for _ in 0..<16 {
                    if middle.frame.midY > readingTop + 20, middle.frame.midY < transcript.frame.maxY - 20 { break }
                    transcript.swipeDown(velocity: .slow)
                }
                XCTAssertTrue(middle.isHittable, "Capture the middle of the long retained transcript")
                let latest = app.buttons["agent-center-v2-return-to-latest"]
                XCTAssertTrue(latest.waitForExistence(timeout: 5))
                XCTAssertLessThanOrEqual(latest.frame.maxY, chrome.frame.minY + 2)
                XCTAssertLessThanOrEqual(transcript.frame.maxY, latest.frame.minY + 2)
                XCTAssertTrue(app.buttons["agent-center-v2-more"].isHittable)
                func capture(_ state: String) {
                    let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    shot.name = "thread-chrome-\(phone ? "phone" : "ipad")-\(material)-\(appearance)-\(state)"
                    shot.lifetime = .keepAlways; add(shot)
                }
                if material != "solid" {
                    // Position real glyphs across the chrome edge, rather than
                    // accepting an empty viewport beneath a translucent surface.
                    var underChrome = false
                    for _ in 0..<12 {
                        underChrome = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message ")).allElementsBoundByIndex.contains {
                            $0.frame.height > 0 && $0.frame.minY < readingTop - 2 && $0.frame.maxY > topChrome.frame.minY + 2
                        }
                        if underChrome { break }
                        let start = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
                        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -14)))
                    }
                    XCTAssertTrue(underChrome, "Capture must contain text scrolled beneath the top chrome")
                }
                capture("middle")
                if phone {
                    composer.tap()
                    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Enable the software keyboard on the disposable simulator")
                    Thread.sleep(forTimeInterval: 1)
                    // Native prediction/shortcut chrome is not always part of
                    // XCUI's keyboard frame; use the harness's UIKit frame.
                    let keyboard = app.descendants(matching: .any).matching(
                        NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-keyboard|")).firstMatch
                    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
                    let fields = keyboard.label.split(separator: ";").reduce(into: [String: Double]()) { result, item in
                        let pair = item.split(separator: "=")
                        if pair.count == 2 { result[String(pair[0])] = Double(pair[1]) }
                    }
                    let keyboardTop = CGFloat(try XCTUnwrap(fields["minY"]))
                    // The floating composer keeps a small margin above the
                    // keyboard (7 pt measured in every translucent material).
                    XCTAssertLessThanOrEqual(chrome.frame.maxY, keyboardTop + 2)
                    XCTAssertGreaterThanOrEqual(chrome.frame.maxY, keyboardTop - 12)
                    XCTAssertLessThanOrEqual(latest.frame.maxY, chrome.frame.minY + 2)
                    capture("middle-keyboard")
                    latest.tap()
                    waitForNewestMessage(newest, above: chrome, in: app.scrollViews["agent-center-v2-transcript"].firstMatch)
                    capture("latest-keyboard")
                }
                // This matrix pins a complete, host-free history so the first
                // message can rest at the actual top without a delayed prepend.
                let first = transcript.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message 0 ")).firstMatch
                for _ in 0..<40 {
                    if first.isHittable, first.frame.minY >= readingTop - 2 { break }
                    transcript.swipeDown(velocity: .fast)
                }
                transcript.swipeDown(velocity: .slow)
                // A loaded simulator spends seconds per query; name the clause
                // that never held instead of a bare 10 s timeout.
                let atTop = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    first.isHittable && first.frame.minY >= readingTop - 2 && first.frame.maxY <= chrome.frame.minY + 2
                }, object: nil)
                if XCTWaiter.wait(for: [atTop], timeout: 30) != .completed {
                    let exists = first.exists, chromeExists = chrome.exists
                    XCTFail("The first history message never rested at the top: first exists=\(exists) "
                        + "hittable=\(exists && first.isHittable) frame=\(exists ? "\(first.frame)" : "-") readingTop=\(readingTop) "
                        + "chrome=\(chromeExists ? "\(chrome.frame)" : "missing")")
                }
                capture(phone ? "first-keyboard" : "first")
                app.terminate()
            }
        }
    }

    /// A search result opens with its match's first line at the top of the
    /// viewport, also when the record is taller than the viewport (a long
    /// reply on a phone, or in a narrow Duo pane), and the reader stays
    /// there while the live head rolls.
    private func exerciseTallSearchLanding(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_TALL"] = phone ? "4000" : "16000"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_LAND"] = "401"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if phone { row.tap() }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        let match = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History record 401 ")).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 20), "The search result opens its record")
        let viewport = transcript.frame
        // Translucent chrome floats over the transcript, whose scroll frame
        // runs beneath it: the reader's first line is the chrome's bottom.
        let topChrome = phone ? app.navigationBars.firstMatch
            : app.descendants(matching: .any)["agent-center-v2-thread-chrome"].firstMatch
        let readingTop = max(viewport.minY, topChrome.exists ? topChrome.frame.maxY : viewport.minY)
        for moment in ["landed", "after-head-rolls"] {
            // The fixture rolls the head every two seconds while the detail shows.
            Thread.sleep(forTimeInterval: moment == "landed" ? 2 : 5)
            let frame = match.frame
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "tall-search-landing-\(moment)"; shot.lifetime = .keepAlways; add(shot)
            XCTAssertGreaterThan(frame.height, viewport.height, "The match must be taller than the viewport")
            XCTAssertGreaterThanOrEqual(frame.minY, readingTop - 2, "\(moment): the match's first line is not under the top chrome")
            XCTAssertLessThanOrEqual(frame.minY, readingTop + 64,
                "\(moment): the match starts the reading region (match \(frame), viewport \(viewport), reading top \(readingTop))")
        }
    }

    /// Only every hundredth record is visible, so each page adds one row and
    /// the transcript is shorter than the viewport. Nothing can be scrolled
    /// to ask for history: it rests on the composer and pages older history
    /// itself, stopping before a page would evict the live head. The head
    /// keeps rolling meanwhile; its new record appears below that history.
    private func exerciseShortTranscript(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_SPARSE"] = "100"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if phone { row.tap() }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        func record(_ index: Int) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History record \(index) ")).firstMatch
        }
        XCTAssertTrue(record(800).waitForExistence(timeout: 20), "An unscrollable transcript must page history without a gesture")
        XCTAssertTrue(record(1200).waitForExistence(timeout: 10), "The rolled head's new record follows the retained history")
        Thread.sleep(forTimeInterval: 3)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "short-transcript-filled"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertFalse(record(700).exists, "A fifth legacy page would evict the live head")
        XCTAssertTrue(record(800).exists, "Head rolls must keep the retained history")
        let newest = record(1200).frame
        XCTAssertLessThanOrEqual(newest.maxY, transcript.frame.maxY + 3)
        XCTAssertGreaterThanOrEqual(newest.maxY, transcript.frame.maxY - 48, "A short transcript rests on the composer")
    }

    /// A following reader keeps history beside the rolled head. A revision
    /// that splits the head drops rows between the viewport and its last
    /// part from the host's window. Those rows stay on screen, and a slow
    /// newer read retains them: the newest rows never vanish, history stays,
    /// and the reader is not left behind Return to latest.
    private func exerciseHeadSplit(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_SPLIT_HEAD"] = "1"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if phone { row.tap() }
        XCTAssertTrue(app.scrollViews["agent-center-v2-transcript"].firstMatch.waitForExistence(timeout: 10))
        let state = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")).firstMatch
        func value(_ field: String) -> String? {
            state.identifier.components(separatedBy: ";").first { $0.hasPrefix(field + "=") }?.components(separatedBy: "=").last
        }
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        // Each read snapshots the whole hierarchy, which takes seconds with a
        // long transcript: read the split's fields from the one that saw it.
        func field(_ name: String, in identifier: String) -> String? {
            identifier.components(separatedBy: ";").first { $0.hasPrefix(name + "=") }?.components(separatedBy: "=").last
        }
        var split = ""
        expectation(for: NSPredicate { _, _ in
            let identifier = state.identifier
            guard field("revisionSplits", in: identifier) == "1" else { return false }
            split = identifier; return true
        }, evaluatedWith: state)
        waitForExpectations(timeout: 15)
        let newest = "fixture-record-\((Int(field("sourceEnd", in: split) ?? "") ?? 0) - 1)"
        // The fixture holds the newer read for five seconds.
        XCTAssertEqual(field("bridged", in: split), "true", split)
        XCTAssertEqual(field("tail", in: split), newest, "The split's unretained rows stay shown")
        XCTAssertEqual(field("atLiveHead", in: split), "true")
        let bridged = XCTAttachment(screenshot: app.screenshot())
        bridged.name = "head-split-bridged"; bridged.lifetime = .keepAlways; add(bridged)
        expectation(for: NSPredicate { _, _ in value("bridged") == "false" && value("historyLoading") == "false" }, evaluatedWith: state)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(value("atLiveHead"), "true")
        XCTAssertGreaterThan(Int(value("windowSegments") ?? "") ?? 0, 1, "A newer page keeps the history, no re-bootstrap")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "head-split-retained"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertFalse(app.buttons["agent-center-v2-return-to-latest"].exists, "A following reader is not left on history")
    }

    /// Field sessions report "preparing" on most refreshes while an agent
    /// works. A status row inserted above the transcript pushed the whole
    /// conversation down and back each time.
    private func exerciseReadProgressPulses(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_READ_PROGRESS_HZ"] = "2"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if phone { row.tap() }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        let status = app.staticTexts["agent-center-v2-read-status"]
        let top = transcript.frame.minY
        var samples = 0
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            XCTAssertFalse(status.exists, "Progress over a shown transcript must not insert a status row")
            XCTAssertEqual(transcript.frame.minY, top, accuracy: 0.5, "Read progress must never move the transcript")
            samples += 1
        }
        XCTAssertGreaterThan(samples, 10, "The pulses must be sampled across several on/off cycles")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "read-progress-steady"; attachment.lifetime = .keepAlways; add(attachment)
    }

    /// Frame-timing benchmark for the rich history fixture. XCUIElement and
    /// XCUICoordinate gestures snapshot the app's whole accessibility tree on
    /// its main thread before every event, which dominates a deep
    /// transcript's timing, so after one launch query this synthesizes flicks
    /// through the runner's daemon session. The app logs frame gaps
    /// (`TESSERA_V2_SCROLL`) and window state (`TESSERA_WINDOW_FIXTURE`).
    func testRichHistoryScrollBenchmark() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let env = ProcessInfo.processInfo.environment
        if let handshake = env["TESSERA_RICH_SCROLL_EXTERNAL_LAUNCH"] {
            // XCUIApplication keeps an automation session that makes SwiftUI
            // maintain the app's accessibility graph. The runner launches the
            // app itself; this test only synthesizes flicks at a known frame.
            let values = (env["TESSERA_RICH_SCROLL_FRAME"] ?? "").split(separator: ",").compactMap { Double($0) }
            guard values.count == 6 else { throw XCTSkip("TESSERA_RICH_SCROLL_FRAME needs x,y,w,h,screenW,screenH") }
            print("TESSERA_BENCH_READY")
            let deadline = Date().addingTimeInterval(120)
            while !FileManager.default.fileExists(atPath: handshake), Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
            Thread.sleep(forTimeInterval: TimeInterval(env["TESSERA_RICH_SCROLL_SETTLE"] ?? "") ?? 8)
            try runRichHistoryFlicks(frame: CGRect(x: values[0], y: values[1], width: values[2], height: values[3]),
                                     screen: CGSize(width: values[4], height: values[5]), orientation: 3, env: env)
            return
        }
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RICH"] = "1"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RECORDS"] = env["TESSERA_RICH_SCROLL_RECORDS"] ?? "3000"
        if env["TESSERA_RICH_SCROLL_CAPACITY"] != "legacy" {
            app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_CAPACITY"] = "device"
        }
        if let tier = env["TESSERA_RICH_SCROLL_TIER"] { app.launchEnvironment["TESSERA_AGENT_CONTENT_TIER"] = tier }
        for name in ["TESSERA_AGENT_RENDERED_COST", "TESSERA_AGENT_RENDERED_CHUNK_COST"] {
            if let value = env[name] { app.launchEnvironment[name] = value }
        }
        app.launchArguments += ["-Diagnostics.VerboseEnabled", "YES"]
        app.launch()
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 15))
        let frame = transcript.frame
        let screen = app.frame
        let orientation = XCUIDevice.shared.orientation.rawValue
        print("TESSERA_BENCH_FRAME x=\(Int(frame.minX)) y=\(Int(frame.minY)) w=\(Int(frame.width)) h=\(Int(frame.height)) screenW=\(Int(screen.width)) screenH=\(Int(screen.height)) orientation=\(orientation)")
        Thread.sleep(forTimeInterval: 3)
        try runRichHistoryFlicks(frame: frame, screen: screen.size, orientation: orientation, env: env)
    }

    func testWindowedTranscriptIndicatorStaysSteadyAcrossHistoryFlicks() throws {
        try runWindowedTranscriptIndicatorFlicks(onPhone: false)
    }

    func testWindowedTranscriptIndicatorStaysSteadyAcrossHistoryFlicksOnPhone() throws {
        try runWindowedTranscriptIndicatorFlicks(onPhone: true)
    }

    private func runWindowedTranscriptIndicatorFlicks(onPhone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = onPhone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RICH"] = "1"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RECORDS"] = "3000"
        app.launchEnvironment["TESSERA_AGENT_SCROLL_INDICATOR_PROBE"] = "1"
        // Diagnostic switches from the runner (rigs only).
        for name in ["TESSERA_AGENT_SCROLL_TRACE"] {
            if let value = ProcessInfo.processInfo.environment[name] { app.launchEnvironment[name] = value }
        }
        // The per-frame trace rides the verbose diagnostics display link.
        if app.launchEnvironment["TESSERA_AGENT_SCROLL_TRACE"] == "1" { app.launchArguments += ["-Diagnostics.VerboseEnabled", "YES"] }
        // Legacy Core capacity forces paging and trimming in a bounded run.
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        if onPhone { row.tap() }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 15))
        let frame = transcript.frame
        Thread.sleep(forTimeInterval: 3)
        // Public press-and-drag flicks from app-relative points: XCTest maps
        // them through the interface orientation. The private runner path the
        // external benchmark uses delivered touches here that never scrolled
        // the transcript (thumb samples without motion), in both orientations.
        // No element queries during the sequence: resolving the transcript
        // would snapshot its deep tree and stall the app's main thread.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let upper = origin.withOffset(CGVector(dx: frame.midX, dy: frame.minY + frame.height * 0.2))
        let lower = origin.withOffset(CGVector(dx: frame.midX, dy: frame.minY + frame.height * 0.85))
        // Each public gesture also waits for the app to idle (about 2.5 s
        // here), so a dozen each way stays well inside the test allowance.
        let flicks = 12
        for index in 0..<(2 * flicks) {
            // Moving the finger down reads older history.
            let toOlder = index < flicks
            (toOlder ? upper : lower).press(forDuration: 0, thenDragTo: toOlder ? lower : upper,
                                            withVelocity: .fast, thenHoldForDuration: 0)
            Thread.sleep(forTimeInterval: 0.3)
        }
        Thread.sleep(forTimeInterval: 3)
        let summary = app.otherElements["agent-transcript-indicator-summary"].firstMatch.value as? String ?? ""
        print("TESSERA_INDICATOR_SUMMARY \(summary)")
        let metrics = Dictionary(uniqueKeysWithValues: summary.split(separator: ";").compactMap { field -> (String, Double)? in
            let parts = field.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let value = Double(parts[1]) else { return nil }
            return (String(parts[0]), value)
        })
        XCTAssertGreaterThan(metrics["samples"] ?? 0, 120, summary)
        XCTAssertGreaterThanOrEqual(metrics["pages"] ?? 0, 3, summary)
        XCTAssertGreaterThanOrEqual(metrics["renders"] ?? 0, 6, summary)
        XCTAssertGreaterThanOrEqual(metrics["reveals"] ?? 0, 3, summary)
        XCTAssertGreaterThanOrEqual(metrics["releases"] ?? 0, 3, summary)
        XCTAssertGreaterThan(metrics["older"] ?? 0, 0.0001, summary)
        XCTAssertGreaterThan(metrics["newer"] ?? 0, 0.0001, summary)
        XCTAssertEqual(metrics["reversals"], 0, summary)
        XCTAssertEqual(metrics["unjustified"], 0, summary)
        XCTAssertEqual(metrics["missing"], 0, summary)
        XCTAssertLessThan(metrics["maxJump"] ?? 1, 0.05, summary)
        // The steps above hold for any target; this pins the placement: each
        // time the thumb fades it stands where the reader is.
        XCTAssertLessThan(metrics["settled"] ?? 1, 0.03, summary)
    }

    private func runRichHistoryFlicks(frame: CGRect, screen: CGSize, orientation: Int, env: [String: String]) throws {
        // The daemon takes points in the portrait device space; device
        // landscape-left maps (x, y) to (screenHeight - y, x).
        func device(_ point: CGPoint) -> CGPoint {
            orientation == UIDeviceOrientation.landscapeLeft.rawValue ? CGPoint(x: screen.height - point.y, y: point.x) : point
        }
        let upper = device(CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.2))
        let lower = device(CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.85))
        let older = Int(env["TESSERA_RICH_SCROLL_SWIPES"] ?? "") ?? 45
        let newer = Int(env["TESSERA_RICH_SCROLL_BACK"] ?? "") ?? 20
        let gap = TimeInterval(env["TESSERA_RICH_SCROLL_GAP"] ?? "") ?? 0.8
        let flick = TimeInterval(env["TESSERA_RICH_SCROLL_FLICK"] ?? "") ?? 0.12
        // `trackpad` scrolls with the pointer instead of a finger: a two-finger
        // swipe of the same distance, as a Magic Keyboard trackpad sends.
        let trackpad = env["TESSERA_RICH_SCROLL_INPUT"] == "trackpad"
        for index in 0..<(older + newer) {
            // Moving the finger down reads older history.
            let toOlder = index < older
            if trackpad {
                // In device space, like the flick: landscape turns the
                // transcript's vertical into the device's horizontal.
                let sign: CGFloat = toOlder ? 1 : -1
                try synthesizeTrackpadScroll(at: device(CGPoint(x: frame.midX, y: frame.midY)),
                                             delta: CGVector(dx: (lower.x - upper.x) * sign, dy: (lower.y - upper.y) * sign),
                                             duration: flick, orientation: 1)
            } else {
                try synthesizeFlick(from: toOlder ? upper : lower, to: toOlder ? lower : upper,
                                    duration: flick, orientation: 1)
            }
            print("TESSERA_BENCH_FLICK \(index) \(Date().timeIntervalSince1970)")
            Thread.sleep(forTimeInterval: gap)
        }
        Thread.sleep(forTimeInterval: 3)
    }

    /// One pointer scroll through the same private event path: the pointer
    /// moves to `point`, then scrolls `delta` over `duration`.
    private func synthesizeTrackpadScroll(at point: CGPoint, delta: CGVector, duration: TimeInterval, orientation: Int) throws {
        guard let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
              let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type,
              let sessionClass = NSClassFromString("XCTRunnerDaemonSession") as? NSObject.Type,
              let session = sessionClass.perform(NSSelectorFromString("sharedSession"))?.takeUnretainedValue() else {
            throw XCTSkip("XCTest event synthesis is unavailable")
        }
        typealias InitMouse = @convention(c) (AnyObject, Selector, CGPoint) -> AnyObject
        typealias Scroll = @convention(c) (AnyObject, Selector, CGVector, Double, Double) -> Void
        typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
        typealias AddPath = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void
        func call<T>(_ object: AnyObject, _ name: String, as type: T.Type) throws -> T {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector), let method = (object as? NSObject)?.method(for: selector) else {
                throw XCTSkip("XCTest event synthesis lacks \(name)")
            }
            return unsafeBitCast(method, to: type)
        }
        let pathAlloc = pathClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let path = try call(pathAlloc, "initForMouseEventsAtLocation:", as: InitMouse.self)(
            pathAlloc, NSSelectorFromString("initForMouseEventsAtLocation:"), point)
        try call(path, "scrollWithDeltaVector:atOffset:duration:", as: Scroll.self)(
            path, NSSelectorFromString("scrollWithDeltaVector:atOffset:duration:"), delta, 0.05, duration)
        let recordAlloc = recordClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let record = try call(recordAlloc, "initWithName:interfaceOrientation:", as: InitRecord.self)(
            recordAlloc, NSSelectorFromString("initWithName:interfaceOrientation:"), "trackpad scroll" as NSString, orientation)
        try call(record, "addPointerEventPath:", as: AddPath.self)(record, NSSelectorFromString("addPointerEventPath:"), path)
        let done = expectation(description: "trackpad scroll")
        var failure: NSError?
        try call(session, "synthesizeEvent:completion:", as: Synthesize.self)(
            session, NSSelectorFromString("synthesizeEvent:completion:"), record) { _, error in
                failure = error
                done.fulfill()
            }
        wait(for: [done], timeout: 30)
        if let failure { throw failure }
    }

    /// One touch flick through the private runner event path that
    /// WebDriverAgent also uses.
    private func synthesizeFlick(from start: CGPoint, to end: CGPoint, duration: TimeInterval, orientation: Int) throws {
        guard let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
              let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type,
              let sessionClass = NSClassFromString("XCTRunnerDaemonSession") as? NSObject.Type,
              let session = sessionClass.perform(NSSelectorFromString("sharedSession"))?.takeUnretainedValue() else {
            throw XCTSkip("XCTest event synthesis is unavailable")
        }
        typealias InitPath = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject
        typealias MovePath = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
        typealias LiftPath = @convention(c) (AnyObject, Selector, Double) -> Void
        typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
        typealias AddPath = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void
        func call<T>(_ object: AnyObject, _ name: String, as type: T.Type) throws -> T {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector), let method = (object as? NSObject)?.method(for: selector) else {
                throw XCTSkip("XCTest event synthesis lacks \(name)")
            }
            return unsafeBitCast(method, to: type)
        }
        // Leaks one path and record per flick; the benchmark issues few.
        let pathAlloc = pathClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let path = try call(pathAlloc, "initForTouchAtPoint:offset:", as: InitPath.self)(
            pathAlloc, NSSelectorFromString("initForTouchAtPoint:offset:"), start, 0)
        let steps = max(8, Int(duration * 60))
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            try call(path, "moveToPoint:atOffset:", as: MovePath.self)(
                path, NSSelectorFromString("moveToPoint:atOffset:"), point, duration * t)
        }
        try call(path, "liftUpAtOffset:", as: LiftPath.self)(path, NSSelectorFromString("liftUpAtOffset:"), duration)
        let recordAlloc = recordClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let record = try call(recordAlloc, "initWithName:interfaceOrientation:", as: InitRecord.self)(
            recordAlloc, NSSelectorFromString("initWithName:interfaceOrientation:"), "flick" as NSString, orientation)
        try call(record, "addPointerEventPath:", as: AddPath.self)(record, NSSelectorFromString("addPointerEventPath:"), path)
        let done = expectation(description: "flick")
        var failure: NSError?
        try call(session, "synthesizeEvent:completion:", as: Synthesize.self)(
            session, NSSelectorFromString("synthesizeEvent:completion:"), record) { _, error in
                failure = error
                done.fulfill()
            }
        wait(for: [done], timeout: 30)
        if let failure { throw failure }
    }

    /// Rich device-sized records: scrolling deep into history and back must
    /// keep transcript rows on screen, never reject a page, and page on.
    func testRichHistoryScrollKeepsTranscriptContent() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        // FL-17 runs the iPhone in portrait with sibling churn (`_CHURN_HZ`,
        // `_CHURN_SELECTED`) while a screen recording looks for blank frames.
        let environment = ProcessInfo.processInfo.environment
        XCUIDevice.shared.orientation = environment["TESSERA_RICH_SCROLL_PORTRAIT"] == "1" ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        for name in ["TESSERA_AGENT_WINDOW_FIXTURE_CHURN_HZ", "TESSERA_AGENT_WINDOW_FIXTURE_CHURN_SELECTED"] {
            if let value = environment[name] { app.launchEnvironment[name] = value }
        }
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RICH"] = "1"
        app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_RECORDS"] = ProcessInfo.processInfo.environment["TESSERA_RICH_SCROLL_RECORDS"] ?? "3000"
        // `legacy` reproduces the four-page window; the default is a current host.
        if ProcessInfo.processInfo.environment["TESSERA_RICH_SCROLL_CAPACITY"] != "legacy" {
            app.launchEnvironment["TESSERA_AGENT_WINDOW_FIXTURE_CAPACITY"] = "device"
        }
        if let tier = ProcessInfo.processInfo.environment["TESSERA_RICH_SCROLL_TIER"] {
            app.launchEnvironment["TESSERA_AGENT_CONTENT_TIER"] = tier
        }
        for name in ["TESSERA_AGENT_RENDERED_COST", "TESSERA_AGENT_RENDERED_CHUNK_COST"] {
            if let value = ProcessInfo.processInfo.environment[name] { app.launchEnvironment[name] = value }
        }
        app.launchArguments += ["-Diagnostics.VerboseEnabled", "YES"]
        app.launch()
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        // A portrait phone opens on the thread list.
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 15) || row.exists)
        if !transcript.exists { row.tap() }
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        let state = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")).firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        func value(_ field: String) -> String? {
            state.identifier.components(separatedBy: ";").first { $0.hasPrefix(field + "=") }?.components(separatedBy: "=").last
        }
        func cursor() -> Int? { value("cursor").flatMap { Int($0.dropFirst(7)) } }
        // One atomic accessibility snapshot: element-by-element queries race
        // with rows that page in or out between the query and the frame read.
        var topRecord: Int?
        func visibleRows() -> Int {
            guard let root = try? transcript.snapshot() else { return -1 }
            let frame = root.frame
            var count = 0
            topRecord = nil
            func walk(_ node: XCUIElementSnapshot) {
                if node.elementType == .staticText, node.label.hasPrefix("History record ") || node.label.hasSuffix("tool calls"),
                   node.frame.maxY > frame.minY + 40, node.frame.minY < frame.maxY - 40 {
                    count += 1
                    if let number = Int(node.label.dropFirst("History record ".count).prefix { $0.isNumber }) {
                        topRecord = min(topRecord ?? .max, number)
                    }
                }
                node.children.forEach(walk)
            }
            walk(root)
            return count
        }
        Thread.sleep(forTimeInterval: 2)
        // Two admitted pages need the reader within a viewport of offset 2800,
        // about 190 records up. 36 swipes travelled 160–186 records depending
        // on simulator load, at any render budget, so 60 keep that margin.
        let swipes = Int(ProcessInfo.processInfo.environment["TESSERA_RICH_SCROLL_SWIPES"] ?? "") ?? 60
        // FL-17's flicks are harder than XCUI's `.fast`: a velocity in points
        // per second drags 65% of the transcript at that speed instead.
        let velocity = environment["TESSERA_RICH_SCROLL_VELOCITY"].flatMap(Double.init)
        func flick(towardHistory: Bool) {
            guard let velocity else {
                if towardHistory { transcript.swipeDown(velocity: .fast) } else { transcript.swipeUp(velocity: .fast) }
                return
            }
            let top = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            let bottom = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
            (towardHistory ? top : bottom).press(forDuration: 0, thenDragTo: towardHistory ? bottom : top,
                                                 withVelocity: XCUIGestureVelocity(CGFloat(velocity)), thenHoldForDuration: 0)
        }
        var blank: [Int] = []
        var behind: [Int] = []
        _ = visibleRows()
        let startTop = topRecord
        var deepestTop = topRecord ?? Int.max
        var previousCursor = cursor()
        var admittedOlderPages = 0
        // A short pause flicks again into the running fling, as a reader does.
        let pause = environment["TESSERA_RICH_SCROLL_PAUSE"].flatMap(Double.init) ?? 0.6
        for index in 0..<swipes {
            flick(towardHistory: true)
            Thread.sleep(forTimeInterval: pause)
            let rows = visibleRows()
            let loaded = cursor()
            if let loaded, let previous = previousCursor, loaded < previous { admittedOlderPages += 1 }
            previousCursor = loaded ?? previousCursor
            if let top = topRecord {
                deepestTop = min(deepestTop, top)
                // The oldest loaded record must stay above the viewport, or
                // the reader has caught up with paging.
                if let loaded, top <= loaded { behind.append(index) }
            }
            print("TESSERA_RICH_SCROLL up=\(index) cursor=\(value("cursor") ?? "nil") segments=\(value("windowSegments") ?? "nil") messages=\(value("messages") ?? "nil") rejected=\(value("rejected") ?? "nil") rows=\(rows) top=\(topRecord.map(String.init) ?? "nil")")
            if rows == 0 { blank.append(index) }
        }
        let back = Int(ProcessInfo.processInfo.environment["TESSERA_RICH_SCROLL_BACK"] ?? "") ?? 12
        for index in 0..<back {
            flick(towardHistory: false)
            Thread.sleep(forTimeInterval: pause)
            let rows = visibleRows()
            print("TESSERA_RICH_SCROLL down=\(index) cursor=\(value("cursor") ?? "nil") segments=\(value("windowSegments") ?? "nil") messages=\(value("messages") ?? "nil") rejected=\(value("rejected") ?? "nil") rows=\(rows)")
            if rows == 0 { blank.append(1000 + index) }
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "rich-history-final"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertEqual(value("rejected"), "0", "Rich history pages must be admitted")
        XCTAssertEqual(blank, [], "The transcript viewport must never be left without rows")
        XCTAssertEqual(behind, [], "Paging must stay ahead of the reader")
        XCTAssertGreaterThanOrEqual(admittedOlderPages, 2, "Scrolling must page several rich pages into history")
        // An XCUI fast swipe moves four to five rich records (160–186 over
        // 36 in both bounded and unbounded render budgets); flings
        // cut short by paging or anchoring would travel much less.
        let travelled = (startTop ?? 0) - deepestTop
        XCTAssertGreaterThanOrEqual(travelled, swipes * 4, "Flings must carry the reader through history (\(travelled) records)")
    }

    func testInitiallyDetachedWindowCanPage() throws {
        try exerciseInitiallyDetachedWindow(phone: false)
    }

    func testInitiallyDetachedWindowCanPageOnPhone() throws {
        try exerciseInitiallyDetachedWindow(phone: true)
    }

    private func exerciseInitiallyDetachedWindow(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "detachedWindow"
        app.launch()
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if !transcript.exists { row.tap() }
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        let state = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")).firstMatch
        XCTAssertTrue(state.identifier.contains("atLiveHead=false"))
        XCTAssertTrue(state.identifier.contains("cursor=offset_700"))
        transcript.swipeDown(velocity: .slow)
        expectation(for: NSPredicate { _, _ in !state.identifier.contains("cursor=offset_700") }, evaluatedWith: state)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(state.identifier.contains("atLiveHead=false"))
    }

    private func exerciseChatFollow(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "chatFollow"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        if phone { row.tap() }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        let tail = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Chat tail")).firstMatch
        XCTAssertTrue(tail.waitForExistence(timeout: 10))
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        Thread.sleep(forTimeInterval: 1)
        capture("chat-initial-bottom")
        XCTAssertLessThanOrEqual(tail.frame.maxY, transcript.frame.maxY + 3, "Delayed bootstrap must open at bottom")
        expectation(for: NSPredicate { _, _ in tail.label.contains("Streaming line 80") }, evaluatedWith: tail)
        waitForExpectations(timeout: 15)
        Thread.sleep(forTimeInterval: 2)
        capture("chat-same-record-growth")
        XCTAssertLessThanOrEqual(tail.frame.maxY, transcript.frame.maxY + 3,
            "Growing the same record must follow its bottom without a new record ID")
        transcript.swipeDown(velocity: .slow)
        Thread.sleep(forTimeInterval: 2)
        let anchorY = tail.frame.minY
        let latest = app.buttons["agent-center-v2-return-to-latest"]
        XCTAssertTrue(latest.isHittable, "Scrolling within the current page must expose Return to Latest")
        XCTAssertGreaterThanOrEqual(latest.frame.minY, transcript.frame.maxY - 1,
            "Return to Latest must reserve space instead of obscuring conversation text")
        capture("chat-detached-before")
        app.buttons["agent-chat-advance"].tap()
        expectation(for: NSPredicate { _, _ in tail.label.contains("Streaming line 120") }, evaluatedWith: tail)
        waitForExpectations(timeout: 5)
        Thread.sleep(forTimeInterval: 2)
        capture("chat-detached-growth")
        XCTAssertEqual(tail.frame.minY, anchorY, accuracy: 3, "New output must not move detached history")
        latest.tap()
        Thread.sleep(forTimeInterval: 2)
        capture("chat-returned-to-latest")
        XCTAssertLessThanOrEqual(tail.frame.maxY, transcript.frame.maxY + 3)
        app.buttons["agent-chat-advance"].tap()
        expectation(for: NSPredicate { _, _ in tail.label.contains("Chat tail 1202") }, evaluatedWith: tail)
        waitForExpectations(timeout: 5)
        Thread.sleep(forTimeInterval: 2)
        capture("chat-coalesced-tools")
        XCTAssertLessThanOrEqual(tail.frame.maxY, transcript.frame.maxY + 3,
            "A new head that regroups the preceding tool run must remain bottom anchored")
    }

    private func exerciseBoundedIngestionWindow(phone: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "ingestionWindow"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-bounded-window-fixture"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "A live fixture thread must remain present in the list")
        if phone { row.tap() }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Shortened preview · some content is omitted"].firstMatch.waitForExistence(timeout: 5),
                      "Bounded previews must visibly disclose omitted content")
        let state = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")).firstMatch
        func value(_ field: String) -> String? {
            state.identifier.components(separatedBy: ";").first { $0.hasPrefix(field + "=") }?.components(separatedBy: "=").last
        }
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 2)
        let initial = try XCTUnwrap(value("cursor").flatMap { Int($0.dropFirst(7)) })
        XCTAssertGreaterThanOrEqual(initial, 1100, "Initial layout must not consume history before a user gesture")
        for _ in 0..<60 {
            if let cursor = value("cursor"), let start = Int(cursor.dropFirst(7)), start < 600 { break }
            transcript.swipeDown(velocity: .fast)
        }
        let oldest = try XCTUnwrap(value("cursor").flatMap { Int($0.dropFirst(7)) })
        XCTAssertLessThan(oldest, 600, "Scrolling must pass the original 512-record cache boundary")
        XCTAssertEqual(value("atLiveHead"), "false")
        XCTAssertLessThanOrEqual(Int(value("windowSegments") ?? "99") ?? 99, 4)
        func capture(_ name: String) {
            // This fixture is entirely SwiftUI; no Metal terminal is present.
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        // A completed swipe can still be decelerating in the compositor.
        // Establish the visual comparison only after the gesture settles,
        // using the same anchor interval that the numeric assertion measures.
        Thread.sleep(forTimeInterval: 1)
        let anchor = try XCTUnwrap(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History record "))
            .allElementsBoundByIndex.first { $0.frame.minY > transcript.frame.minY + 30 && $0.frame.maxY < transcript.frame.maxY - 60 })
        let label = anchor.label; let y = anchor.frame.minY
        capture("bounded-window-deep-history")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(value("revisionSplits"), "1", "The native reducer must apply a retained-page split during detached history")
        let retained = app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(retained.exists)
        XCTAssertEqual(retained.frame.minY, y, accuracy: 3, "A live-head update must not move detached history")
        capture("bounded-window-live-head-does-not-move-history")
        for _ in 0..<60 {
            if let cursor = value("cursor"), let start = Int(cursor.dropFirst(7)), start > oldest { break }
            transcript.swipeUp(velocity: .fast)
        }
        let newer = try XCTUnwrap(value("cursor").flatMap { Int($0.dropFirst(7)) })
        XCTAssertGreaterThan(newer, oldest, "Scrolling toward the live head must load evicted newer history")
        XCTAssertLessThanOrEqual(Int(value("windowSegments") ?? "99") ?? 99, 4)
        capture("bounded-window-forward-history")
        // A fast phone gesture can legitimately reach the live head while
        // fetching the newer range. Detach again so the explicit Return to
        // Latest action is exercised rather than requiring an obsolete button.
        for _ in 0..<20 {
            if value("atLiveHead") == "false" { break }
            transcript.swipeDown(velocity: .fast)
        }
        XCTAssertEqual(value("atLiveHead"), "false")
        let latest = app.buttons["agent-center-v2-return-to-latest"]
        XCTAssertTrue(latest.isHittable)
        XCTAssertGreaterThanOrEqual(latest.frame.minY, transcript.frame.maxY - 1,
            "The history return control must not overlap the reading viewport")
        latest.tap()
        let caughtUp = NSPredicate { _, _ in value("atLiveHead") == "true" }
        expectation(for: caughtUp, evaluatedWith: state)
        waitForExpectations(timeout: 5)
        Thread.sleep(forTimeInterval: 2.5)
        XCTAssertEqual(value("atLiveHead"), "true", "Returning to latest must not immediately page backward from stale edge geometry")
        capture("bounded-window-returned-to-latest")
    }

    func testAgentCenterLiveConversationAndHistory() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["TESSERA_AGENT_CENTER_LIVE_UI"] == "1",
              let config = env["TESSERA_LIVE_SCROLL_CONFIG_B64"],
              let codexSession = env["TESSERA_VERIFY_CODEX_SESSION"],
              let claudeSession = env["TESSERA_VERIFY_CLAUDE_SESSION"] else {
            throw XCTSkip("Requires an explicitly authorized live Agent Center fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_LIVE_SCROLL_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_LIVE_VERIFY"] = "1"
        app.launchEnvironment["TESSERA_LIVE_SCROLL_CONFIG_B64"] = config
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        for session in [codexSession, claudeSession] {
            let row = app.buttons["agent-center-v2-thread-\(session)"]
            XCTAssertTrue(row.waitForExistence(timeout: 60))
            row.tap()
            XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-detail"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["agent-center-v2-open-terminal"].exists)
        }
        let search = app.searchFields["agent-center-v2-search"]
        XCTAssertTrue(search.exists)
        for (provider, name) in [("pi", "Pi"), ("opencode", "OpenCode")] {
            let clear = search.buttons["Clear text"]
            if clear.exists { clear.tap() }
            search.tap()
            let query = "Tessera \(name) verification complete"
            search.typeText(query)
            XCTAssertEqual(search.value as? String, query)
            let result = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "agent-center-v2-search-result-\(provider)-", query)).firstMatch
            let found = result.waitForExistence(timeout: 45)
            XCTAssertTrue(found, "\(name) historical result must be searchable through the real projector")
            result.tap()
            XCTAssertTrue(app.staticTexts[query + "."].waitForExistence(timeout: 30))
        }
        print("TESSERA_AGENT_LIVE_UI verified=codex,claude,pi-history,opencode-history")
    }

    func testSetLandscapeOnly() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        usleep(500_000)
    }

    func testSetLandscapeWithActiveApp() throws {
        try requireVisualCaptureRun()
        // iPhone SpringBoard does not adopt a landscape orientation on its own.
        // Keep Tessera active while changing the device orientation so the
        // orientation persists for the following external simctl captures.
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_FORCE_TOUR_STEP"] = "0"
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        usleep(500_000)
    }

    func testWhatsNewCardListsSixRowsAtLargestText() throws {
        try requireVisualCaptureRun()
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-tessera.nearbyBootstrap.completed.v1", "YES",
            "-tessera.pref.hasSeenWelcome", "YES",
            "-tessera.pref.lastSeenWhatsNewVersion", "0.4.1",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["What's New in 0.4.2"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["whats-new-show-me"].exists)
        // Largest text overflows the card, so later rows only become hittable
        // by scrolling. On a landscape iPad XCUITest treats the screen as
        // portrait (its captures come out rotated), so swipeUp() reaches the
        // card sideways. Drag along the card's own up direction instead, from
        // the done button's side toward the card's middle: element frames and
        // synthesized points share one space whatever the capture thinks.
        let done = app.buttons["whats-new-done"]
        let card = app.descendants(matching: .any)["whats-new-card"].firstMatch
        func scrollCard() {
            let up = CGVector(dx: card.frame.midX - done.frame.midX, dy: card.frame.midY - done.frame.midY)
            let base = done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            base.withOffset(CGVector(dx: up.dx * 0.45, dy: up.dy * 0.45)).press(forDuration: 0.05,
                thenDragTo: base.withOffset(CGVector(dx: up.dx * 1.5, dy: up.dy * 1.5)), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        for title in ["Review an Agent's Changes", "Comment on Docs and Pages", "Open Terminal Links",
                      "Agent Forwarding", "Pane to Thread", "Icons in Any Font"] {
            let row = app.staticTexts[title]
            for _ in 0..<20 {
                if row.isHittable { break }
                scrollCard()
            }
            XCTAssertTrue(row.isHittable, "missing release row: \(title) (card \(card.frame), done \(done.frame))")
        }
        XCTAssertTrue(done.isHittable)
        XCTAssertGreaterThanOrEqual(done.frame.height, 44)
        mark("whats-new-largest-text")
        done.tap()
        XCTAssertFalse(app.buttons["whats-new-done"].exists)
    }

    func testCaptureOnboardingLayoutMatrix() throws {
        try requireVisualCaptureRun()
        let app = XCUIApplication()
        continueAfterFailure = false
        let orientations: [(String, UIDeviceOrientation)] = [
            ("portrait", .portrait),
            ("landscape", .landscapeLeft),
        ]

        for (orientationName, orientation) in orientations {
            app.terminate()
            app.launchEnvironment.removeValue(forKey: "TESSERA_FORCE_TOUR_STEP")
            app.launchEnvironment["TESSERA_FORCE_TOUR_WELCOME"] = "1"
            app.launch()
            XCUIDevice.shared.orientation = orientation

            let welcome = app.staticTexts["Welcome to Tessera"]
            XCTAssertTrue(
                welcome.waitForExistence(timeout: 5),
                "missing onboarding welcome in \(orientationName)"
            )
            usleep(600_000)
            mark("onboarding-\(orientationName)-welcome")
            usleep(1_500_000)

            app.terminate()
            app.launchEnvironment.removeValue(forKey: "TESSERA_FORCE_TOUR_WELCOME")
            app.launchEnvironment["TESSERA_FORCE_TOUR_STEP"] = "0"
            app.launch()
            XCUIDevice.shared.orientation = orientation

            for step in 0..<11 {
                let counter = app.staticTexts["STEP \(step + 1) OF 11"]
                XCTAssertTrue(
                    counter.waitForExistence(timeout: 5),
                    "missing onboarding step \(step + 1) in \(orientationName)"
                )
                usleep(600_000)

                mark("onboarding-\(orientationName)-step-\(step + 1)")
                usleep(1_500_000)

                if step < 10 {
                    let next = app.buttons["onboarding-next"]
                    XCTAssertTrue(next.waitForExistence(timeout: 2), "next button is missing")
                    next.tap()
                }
            }
        }
    }

    func testFilesContextMenuLifecycle() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.activate()

        let row = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "README.md")
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "README fixture row is missing")

        mark("before-long-press")
        // Give the external simctl recorder an unmistakable stable frame
        // after XCUITest's runner completes its portrait -> landscape change.
        usleep(500_000)
        row.press(forDuration: 1.1)
        mark("menu-presented")
        usleep(1_200_000)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.10)).tap()
        mark("menu-dismissed")
        usleep(1_500_000)
        mark("post-dismiss-settled")
    }

    func testAgentCenterMarkdownRendersStructuredReplyWithoutTabs() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "markdown"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-claude-thread-visual"]
        if !app.staticTexts["Deployment summary"].waitForExistence(timeout: 5), row.exists { row.tap() }
        XCTAssertTrue(app.staticTexts["Deployment summary"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Back up state"].exists)
        XCTAssertTrue(app.staticTexts["Check"].exists)
        XCTAssertTrue(app.staticTexts["passing"].exists)
        XCTAssertTrue(app.buttons["Copy Code"].exists)
        XCTAssertFalse(app.staticTexts["# Deployment summary"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-tab-activity"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-tab-changes"].exists)
        // An agent-written link to a host file is a real, tappable link.
        let report = app.links["test report"]
        XCTAssertTrue(report.waitForExistence(timeout: 5), "file link must be exposed as a link")
        XCTAssertTrue(app.links["plan"].exists, "file link inside a quote must be exposed as a link")
        let links = XCTAttachment(screenshot: app.screenshot())
        links.name = "markdown-file-links"; links.lifetime = .keepAlways; add(links)
        if report.isHittable { report.tap() }
        usleep(1_500_000)
        let tapped = XCTAttachment(screenshot: app.screenshot())
        tapped.name = "markdown-file-link-tapped"; tapped.lifetime = .keepAlways; add(tapped)
    }

    func testAgentStreamingRetainsAVisibleTranscriptAfterSourceReset() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "streaming"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launch()
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 8))
        transcript.swipeDown(velocity: .fast)
        transcript.swipeDown(velocity: .fast)
        captureAgentHistory("streaming-before")
        Thread.sleep(forTimeInterval: 5)
        captureAgentHistory("streaming-after")
        let rows = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message "))
        let viewport = transcript.frame
        XCTAssertTrue(rows.allElementsBoundByIndex.contains {
            let frame = $0.frame
            return frame.width > 0 && frame.height > 0
                && viewport.contains(CGPoint(x: frame.midX, y: frame.midY))
                && $0.isHittable
        },
                      "A replaced history anchor must not leave an empty transcript viewport")
    }

    func testSessionQueueKeepsUpWithTwoSustainedOutputStreams() throws {
        try runSessionQueuePressure(tmux: false)
    }

    func testSessionQueueKeepsUpWithTwoTmuxControlStreams() throws {
        try runSessionQueuePressure(tmux: true)
    }

    private func runSessionQueuePressure(tmux: Bool) throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_SESSION_QUEUE_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_QUEUE_TMUX"] = tmux ? "1" : "0"
        let rounds = min(9_000, max(1, Int(ProcessInfo.processInfo.environment["TESSERA_QUEUE_ROUNDS"] ?? "900") ?? 900))
        app.launchEnvironment["TESSERA_QUEUE_ROUNDS"] = String(rounds)
        app.launchEnvironment["TESSERA_QUEUE_BURST"] = ProcessInfo.processInfo.environment["TESSERA_QUEUE_BURST"] ?? "16"
        if let legacyPublication = ProcessInfo.processInfo.environment[
            "TESSERA_QUEUE_LEGACY_PUBLICATION"
        ] {
            app.launchEnvironment["TESSERA_QUEUE_LEGACY_PUBLICATION"] = legacyPublication
        }
        app.launch()
        let status = app.staticTexts["session-queue-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 8)
        captureAgentHistory("queue-under-load")
        let done = NSPredicate(format: "label CONTAINS %@", "done=true")
        expectation(for: done, evaluatedWith: status)
        waitForExpectations(timeout: Double(rounds) * 0.016 + 45)
        captureAgentHistory("queue-drained")
        XCTAssertTrue(status.label.contains("orderFailures=0"), status.label)
        let maximum = status.label.components(separatedBy: "maxAgeMs=").last?
            .components(separatedBy: " ").first.flatMap(Int.init)
        XCTAssertLessThan(try XCTUnwrap(maximum), 1_000, status.label)
        let maximumInput = status.label.components(separatedBy: "maxInputMs=").last?
            .components(separatedBy: " ").first.flatMap(Int.init)
        XCTAssertLessThan(try XCTUnwrap(maximumInput), 250, status.label)
    }

    func testAgentDiscoveryKeepsRowsStationaryWhilePolling() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "discovery"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launch()
        let claude = app.staticTexts["Claude stable row"].firstMatch
        let codex = app.staticTexts["Codex stable row"].firstMatch
        XCTAssertTrue(claude.waitForExistence(timeout: 8))
        XCTAssertTrue(codex.waitForExistence(timeout: 8))
        let firstY = claude.frame.minY
        let secondY = codex.frame.minY
        captureAgentHistory("discovery-before")
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.15)
            XCTAssertEqual(claude.frame.minY, firstY, accuracy: 1)
            XCTAssertEqual(codex.frame.minY, secondY, accuracy: 1)
        }
        captureAgentHistory("discovery-after")
    }

    func testAgentListRowsFollowSectionMoves() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "sectionMoves"
        app.launch()
        // A row that moved sections once kept the label it first had there.
        let settled = [
            ("moves-a", "Migrate signing tokens, waitingForInput"),
            ("moves-b", "Pricing page copy, finished"),
            ("moves-c", "Document npm scripts, finished"),
        ]
        for (session, label) in settled {
            let row = app.buttons["agent-center-v2-thread-\(session)"]
            wait(for: [expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: row)], timeout: 15)
        }
        captureAgentHistory("section-moves-settled")
        // ...and took no taps. The scene first selects moves-a.
        let fixture = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")
        ).firstMatch
        for session in ["moves-c", "moves-b", "moves-a"] {
            app.buttons["agent-center-v2-thread-\(session)"].tap()
            wait(for: [expectation(for: NSPredicate(format: "identifier ENDSWITH %@", ";selected=\(session)"),
                                   evaluatedWith: fixture)], timeout: 5)
        }
    }

    func testAgentHistoryLoadsWhileScrollingAndPreservesPosition() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "history"
        app.launch()
        let transcript = app.scrollViews["agent-center-v2-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["load older"].exists)
        let fixture = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")
        ).firstMatch
        XCTAssertTrue(fixture.identifier.contains("cursor=60;historyLoading=false"), "A long transcript should begin at the latest loaded page")
        let newest = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message 179 ")).firstMatch
        XCTAssertTrue(newest.isHittable, "Opening a thread must show its conversational tail")
        for _ in 0..<8 {
            if fixture.identifier.contains("historyLoading=true") { break }
            transcript.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(fixture.identifier.contains("cursor=60;"), "Capture the anchor before the first prepend")
        XCTAssertTrue(fixture.identifier.contains("historyLoading=true"), "Approaching history must automatically load a page")
        let visible = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History message "))
            .allElementsBoundByIndex.first { element in
                let frame = element.frame
                // AX can throw while asking an offscreen lazy text row for
                // an activation point. Filter by viewport geometry first;
                // the chosen row must still pass hittability below.
                return frame.minY > transcript.frame.minY + 25
                    && frame.maxY < transcript.frame.maxY - 25
                    && frame.width > 0 && frame.height > 0 && element.isHittable
            }
        let anchorLabel = try XCTUnwrap(visible).label
        // An index-bound XCUI element would silently become a different row
        // after prepend. Resolve the same message text on both sides instead.
        let anchor = app.staticTexts[anchorLabel]
        let before = anchor.frame.minY
        let beforeX = anchor.frame.minX
        captureAgentHistory("history-before")
        let loaded = NSPredicate { _, _ in fixture.identifier.contains("cursor=30;") }
        expectation(for: loaded, evaluatedWith: nil)
        waitForExpectations(timeout: 20)
        XCTAssertTrue(anchor.isHittable, "The original message must remain visible after prepend")
        XCTAssertEqual(anchor.frame.minY, before, accuracy: 4, "Prepending must preserve the visible message and its pixel offset")
        XCTAssertEqual(anchor.frame.minX, beforeX, accuracy: 1, "Prepending must preserve the transcript gutter")
        captureAgentHistory("history-after")
        XCTAssertFalse(app.buttons["load older"].exists)
    }

    func testAgentShortHistoryRetriesAndFillsWithoutAButton() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "shortHistory"
        app.launch()
        let fixture = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")
        ).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 8))
        let loaded = NSPredicate { _, _ in fixture.identifier.contains("cursor=58;") }
        expectation(for: loaded, evaluatedWith: nil)
        waitForExpectations(timeout: 12)
        captureAgentHistory("history-retried")
        XCTAssertFalse(app.buttons["load older"].exists)
    }

    /// Each live prompt card Core publishes from a real TUI screen, answered
    /// in place. The fixture logs the answer goal instead of writing to a
    /// terminal; the aggregate reviewer grades the retained `prompt-` shots.
    func testAgentLivePromptCardsAnswerInPlace() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        func open(_ variant: String, showing text: String) -> XCUIElement {
            app.terminate()
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "prompt"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_PROMPT"] = variant
            app.launch()
            let marker = app.staticTexts[text]
            if !marker.waitForExistence(timeout: 5) {
                let row = app.buttons["agent-center-v2-thread-claude-thread-visual"]
                if row.exists { row.tap() }
            }
            XCTAssertTrue(marker.waitForExistence(timeout: 8), "\(variant) card is missing \(text)")
            marker.swipeUp(velocity: .slow)
            Thread.sleep(forTimeInterval: 1)
            return marker
        }
        func answer(_ id: String) -> XCUIElement { app.descendants(matching: .any)["agent-center-v2-answer-\(id)"].firstMatch }
        func control(_ kind: String) -> XCUIElement { answer("control-\(kind)") }

        _ = open("question", showing: "Which database should the service use for the new ledger?")
        for id in ["1", "2", "3", "4", "5"] { XCTAssertTrue(answer(id).exists, "question option \(id)") }
        XCTAssertTrue(app.staticTexts["Mature, transactional, already deployed."].exists)
        XCTAssertTrue(control("cancel").exists)
        captureAgentHistory("prompt-question")
        answer("4").tap()
        let field = answer("text")
        XCTAssertTrue(field.waitForExistence(timeout: 3), "the freeform row opens a text field")
        field.tap()
        dismissQuickPathTutorialIfNeeded(in: app)
        field.typeText("CockroachDB")
        Thread.sleep(forTimeInterval: 1)
        if app.keyboards.firstMatch.exists {
            XCTAssertLessThanOrEqual(field.frame.maxY, app.keyboards.firstMatch.frame.minY + 1,
                                     "the software keyboard must not hide the answer field")
        }
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertGreaterThanOrEqual(field.frame.minY, transcript.frame.minY - 1,
                                    "the answer field is scrolled fully into the transcript")
        XCTAssertTrue(answer("send").isHittable)
        captureAgentHistory("prompt-question-freeform-typing")

        _ = open("typed", showing: "Which database should the service use for the new ledger?")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "CockroachDB, with a read replica")).firstMatch.exists,
                      "text already typed in the terminal is shown")
        captureAgentHistory("prompt-typed")

        _ = open("multiSelect", showing: "Which features should ship first?")
        for id in ["1", "2", "3"] { XCTAssertTrue(answer(id).exists, "multi-select option \(id)") }
        XCTAssertTrue(control("next").exists)
        captureAgentHistory("prompt-multi-select")

        _ = open("review", showing: "Ready to submit your answers?")
        XCTAssertTrue(answer("1").exists)
        captureAgentHistory("prompt-review")

        _ = open("text", showing: "Describe the rollout window you prefer.")
        XCTAssertTrue(answer("text").exists, "a text-only prompt shows its field directly")
        XCTAssertTrue(control("skip").exists)
        captureAgentHistory("prompt-text")

        _ = open("deferred", showing: "2 questions waiting")
        XCTAssertTrue(control("open").isHittable)
        captureAgentHistory("prompt-deferred")

        _ = open("permission", showing: "Allow Claude Code to run this command?")
        for id in ["1", "2", "3", "4"] { XCTAssertTrue(answer(id).exists, "permission option \(id)") }
        captureAgentHistory("prompt-permission")
        answer("1").tap()
    }

    /// L-11 on the host-free laptop display at accessibility3: a question
    /// taller than the space above the fold lands on its top, and the
    /// reader's own drags still move the conversation both ways afterwards
    /// (Duo retest M5 item 6).
    func testAgentLaptopTallQuestionScrollsFreely() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] =
            ProcessInfo.processInfo.environment["TESSERA_AGENT_LAPTOP_SCENE"] ?? "prompt"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_LAPTOP_STATE"] = "needs"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_LAPTOP"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE"] = "accessibility3"
        app.launch()
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 8), "the thread is open above the fold")
        let first = app.descendants(matching: .any)["agent-center-v2-answer-1"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 8), "the question's first choice")
        Thread.sleep(forTimeInterval: 2)
        captureAgentHistory("laptop-tall-question-landed")
        let area = transcript.frame
        print("TESSERA_LAPTOP_QUESTION transcript=\(area) first=\(first.frame)")
        func drag(from: CGFloat, to: CGFloat) -> CGFloat {
            let before = first.frame.minY
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: area.midX, dy: area.minY + area.height * from))
                .press(forDuration: 0.1,
                       thenDragTo: origin.withOffset(CGVector(dx: area.midX, dy: area.minY + area.height * to)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
            Thread.sleep(forTimeInterval: 1)
            let moved = first.frame.minY - before
            print("TESSERA_LAPTOP_QUESTION drag \(from)->\(to) moved=\(moved) first=\(first.frame)")
            return moved
        }
        /// The simulator sometimes loses part of a synthesized drag: the
        /// synthesizer holds after a few moves, or a late system-gesture gate
        /// keeps the moves from the scroll view. The conversation keeps what
        /// it got, so a short drag is repeated; one pulled back to the
        /// question would come back empty every time.
        func drags(from: CGFloat, to: CGFloat) -> CGFloat {
            var total: CGFloat = 0
            for _ in 0..<3 where abs(total) <= 40 { total += drag(from: from, to: to) }
            return total
        }
        XCTAssertLessThan(drags(from: 0.8, to: 0.3), -40, "dragging up shows more of the question")
        captureAgentHistory("laptop-tall-question-dragged-up")
        XCTAssertGreaterThan(drags(from: 0.3, to: 0.8), 40, "dragging down goes back toward the conversation")
        XCTAssertGreaterThan(drags(from: 0.3, to: 0.8), 40, "and on into the conversation above the question")
        captureAgentHistory("laptop-tall-question-dragged-down")
    }

    private func captureAgentHistory(_ name: String) {
        // This fixture contains native SwiftUI only, with no Metal terminal.
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAgentComposerActionFeedback() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = ProcessInfo.processInfo.environment["TESSERA_AGENT_COMPACT_PORTRAIT"] == "1" ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "outgoing"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-codex-thread-visual"]
        if !app.buttons["agent-center-v2-dictation"].waitForExistence(timeout: 2), row.exists { row.tap() }
        let composer = app.descendants(matching: .any)["agent-center-v2-composer"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("Check the next instruction.")
        let send = app.buttons["agent-center-v2-send"]
        XCTAssertTrue(send.isHittable)
        send.tap()
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(send.label, "Sending Message")
        composer.typeText(" Additional edit")
        usleep(4_000_000)
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue((composer.value as? String)?.hasSuffix("Additional edit") == true)
        send.press(forDuration: 0.7)
        let queue = app.buttons["Queue Message"]
        XCTAssertTrue(queue.waitForExistence(timeout: 3))
        queue.tap()
        XCTAssertFalse(send.isEnabled)
        usleep(4_000_000)

        let attach = app.buttons["agent-center-v2-attach"]
        XCTAssertTrue(attach.isHittable)
        attach.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        cancel.tap()
        XCTAssertTrue(attach.waitForExistence(timeout: 3))
        attach.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        let file = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "tessera-attachment-fixture")).firstMatch
        if !file.waitForExistence(timeout: 2) {
            let browse = app.buttons["Browse"].firstMatch
            if browse.exists { browse.tap() }
            if !file.waitForExistence(timeout: 2) {
                let local = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "On My i")).firstMatch
                XCTAssertTrue(local.waitForExistence(timeout: 5))
                local.tap()
                let folder = app.cells.matching(NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@", "Tessera, Container", "Tessera,")).firstMatch
                XCTAssertTrue(folder.waitForExistence(timeout: 5))
                folder.tap()
            }
        }
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.tap()
        let open = app.buttons["Open"].firstMatch
        if open.waitForExistence(timeout: 1) { open.tap() }
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        XCTAssertEqual(attach.label, "Uploading Attachment")
        composer.tap()
        composer.typeText("Review this file")
        usleep(4_000_000)
        XCTAssertTrue((composer.value as? String)?.contains("Review this file") == true)
        XCTAssertTrue((composer.value as? String)?.contains("/fixture/private-upload/tessera-attachment-fixture.txt") == true)
        XCTAssertTrue(app.buttons["agent-center-v2-send"].isEnabled)
    }

    /// The connection-free fixture exercises both choices in the exact
    /// production alert. Provider delivery and one-key consumption are
    /// covered by the coordinator and adapter suites.
    func testAgentSendAnywayAlertKeepsOrSubmitsTheReturnedDraft() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "sendAnyway"
        app.launch()
        let alert = app.alerts["Agent Center"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        // Native alert actions can omit SwiftUI accessibility identifiers.
        // Match the exact visible label as well, while requiring a real,
        // hittable button before either action is exercised.
        let sendAnyway = alert.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
            "agent-center-send-anyway", "Send Anyway")).firstMatch
        XCTAssertTrue(sendAnyway.waitForExistence(timeout: 3))
        XCTAssertTrue(sendAnyway.isHittable)
        XCTAssertEqual(sendAnyway.label, "Send Anyway")
        XCTAssertTrue(alert.buttons["OK"].isHittable)
        captureAgentHistory("send-anyway-eligible-alert")
        mark("agent-send-anyway-alert")
        holdForExternalCapture()

        alert.buttons["OK"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        let composer = app.descendants(matching: .any)["agent-center-v2-composer"].firstMatch
        func openSelectedFixtureThreadIfNeeded() {
            if !composer.waitForExistence(timeout: 2) {
                let row = app.buttons["agent-center-v2-thread-claude-thread-visual"]
                XCTAssertTrue(row.waitForExistence(timeout: 3))
                XCTAssertTrue(row.isHittable)
                row.tap()
            }
            XCTAssertTrue(composer.waitForExistence(timeout: 5))
        }
        openSelectedFixtureThreadIfNeeded()
        XCTAssertEqual(composer.value as? String, "Please check the next result.", "OK must keep the returned draft")
        XCTAssertTrue(app.buttons["agent-center-v2-send"].isEnabled)

        app.terminate()
        app.launch()
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(sendAnyway.isHittable)
        sendAnyway.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        openSelectedFixtureThreadIfNeeded()
        let dictation = app.buttons["agent-center-v2-dictation"]
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (composer.value as? String)?.isEmpty == true
                && dictation.exists && dictation.isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 8), .completed)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
            "agent-center-send-anyway", "Send Anyway")).firstMatch.exists, "the one-shot approval must be consumed")
        XCTAssertFalse(alert.exists)
        captureAgentHistory("send-anyway-submitted-draft")
        mark("agent-send-anyway-submitted")
        holdForExternalCapture()
    }

    func testAgentComposerNativeKeyboardGeometry() throws {
        try requireVisualCaptureRun()
        let portrait = ProcessInfo.processInfo.environment["TESSERA_AGENT_COMPACT_PORTRAIT"] == "1"
        XCUIDevice.shared.orientation = portrait ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "outgoing"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE"] =
            ProcessInfo.processInfo.environment["TESSERA_AGENT_COMPOSER_DYNAMIC_TYPE"] ?? "standard"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-codex-thread-visual"]
        if !app.buttons["agent-center-v2-dictation"].waitForExistence(timeout: 2), row.exists { row.tap() }
        let composer = app.descendants(matching: .any)["agent-center-v2-composer"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("Check the next instruction.")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        usleep(1_000_000)
        // UIKit's full frame includes native prediction/shortcut chrome that
        // XCUI's keyboard element may omit from its own bounding rectangle.
        let marker = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-keyboard|")
        ).firstMatch
        let fields = marker.label.split(separator: ";").reduce(into: [String: Double]()) { result, item in
            let pair = item.split(separator: "=")
            if pair.count == 2 { result[String(pair[0])] = Double(pair[1]) }
        }
        let top = try XCTUnwrap(fields["minY"])
        XCTAssertGreaterThan(try XCTUnwrap(fields["height"]), 100)
        let gap = top - composer.frame.maxY
        XCTAssertGreaterThanOrEqual(gap, -1, "input must stay above the native keyboard")
        XCTAssertLessThanOrEqual(gap, 35, "only composer padding may separate the input from keyboard chrome")
        XCTAssertTrue(app.buttons["agent-center-v2-send"].isHittable)
        print("TESSERA_AGENT_COMPOSER_GEOMETRY portrait=\(portrait) gap=\(gap) composer=\(composer.frame) nativeKeyboardTop=\(top)")
        mark("agent-composer-native-keyboard")
        usleep(5_000_000)
        composer.typeText("\nSecond line\nThird line\nFourth line\nFifth line")
        XCTAssertTrue((composer.value as? String)?.hasSuffix("Fifth line") == true)
        XCTAssertGreaterThanOrEqual(top - composer.frame.maxY, -1)
        XCTAssertLessThanOrEqual(top - composer.frame.maxY, 35)
        XCTAssertTrue(app.buttons["agent-center-v2-send"].isHittable)
    }

    func testAgentCenterCompactComposerAndPendingMessage() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = ProcessInfo.processInfo.environment["TESSERA_AGENT_COMPACT_PORTRAIT"] == "1" ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "outgoing"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-codex-thread-visual"]
        if !app.buttons["agent-center-v2-dictation"].waitForExistence(timeout: 2), row.exists { row.tap() }
        XCTAssertTrue(app.buttons["agent-center-v2-dictation"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["agent-center-v2-send"].exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "waiting for transcript…")).firstMatch.exists)
        let composer = app.descendants(matching: .any)["agent-center-v2-composer"].firstMatch
        XCTAssertTrue(composer.exists)
        XCTAssertLessThan(composer.frame.height, 60)
        composer.tap()
        composer.typeText("Check the result")
        composer.typeText("\nSecond line")
        XCTAssertEqual(composer.value as? String, "Check the result\nSecond line", "Return must insert a newline, not submit or clear the draft")
        XCTAssertTrue(app.buttons["agent-center-v2-send"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["agent-center-v2-dictation"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-send"].isHittable)
        XCTAssertGreaterThanOrEqual(app.buttons["agent-center-v2-send"].frame.height, 44)
    }

    /// The send glyph carries the ⌘↩ hint only while it sends. XCUITest's
    /// `typeKey` never delivers Return itself here (the text view receives
    /// only the modifier presses), so the Return, ⇧Return, ⌘Return and
    /// ⌃Return behaviour is driven over real HID by
    /// scripts/uitest/run-agent-composer-hardware-keys.sh.
    func testAgentComposerSendShortcutHint() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = ProcessInfo.processInfo.environment["TESSERA_AGENT_COMPACT_PORTRAIT"] == "1" ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "outgoing"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_HARDWARE_KEYBOARD"] = "1"
        app.launch()
        let row = app.buttons["agent-center-v2-thread-codex-thread-visual"]
        if !app.buttons["agent-center-v2-dictation"].waitForExistence(timeout: 2), row.exists { row.tap() }
        XCTAssertTrue(app.buttons["agent-center-v2-dictation"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["agent-center-v2-dictation"].value as? String ?? "", "", "the microphone carries no send hint")
        let composer = app.descendants(matching: .any)["agent-center-v2-composer"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8))
        composer.tap()
        composer.typeText("First line")
        composer.typeText("\nSecond line")
        XCTAssertEqual(composer.value as? String, "First line\nSecond line", "software Return must insert a newline")
        let send = app.buttons["agent-center-v2-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 3))
        XCTAssertEqual(send.value as? String, "Command return")
        XCTAssertGreaterThanOrEqual(send.frame.height, 44)
        mark("agent-composer-send-shortcut-hint")
        let hint = XCTAttachment(screenshot: app.screenshot())
        hint.name = "agent-composer-send-shortcut-hint"
        hint.lifetime = .keepAlways
        add(hint)
        send.tap()
        XCTAssertEqual(send.label, "Sending Message")
        XCTAssertEqual(send.value as? String ?? "", "", "no hint while the send is pending")
    }

    func testAgentCenterV2HarnessCoversThreadHierarchyAndActions() throws {
        try requireVisualCaptureRun()
        // The list and the thread side by side exist only on a regular-width iPad.
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad side-by-side layout") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-list"]
            .waitForExistence(timeout: 8), "V2 thread list is missing")
        XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-detail"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-thread-claude-thread-visual"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-thread-codex-thread-visual"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-answer-1"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-answer-2"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-answer-3"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-tab-live"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-tab-activity"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-tab-changes"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-fork"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-more"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-open-terminal"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-new"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-dictation"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-send"].exists)
        XCTAssertFalse(app.buttons["agent-center-v2-interrupt"].exists)
        app.buttons["agent-center-v2-thread-codex-thread-visual"].tap()
        XCTAssertTrue(app.buttons["agent-center-v2-interrupt"].waitForExistence(timeout: 3))
        app.buttons["agent-center-v2-thread-claude-thread-visual"].tap()
        XCTAssertTrue(app.staticTexts["ubuntu-prod"].exists)
        XCTAssertTrue(app.staticTexts["mac-mini"].exists)
        XCTAssertTrue(app.staticTexts["Live Terminals"].exists)
        XCTAssertTrue(app.buttons["agent-center-v2-candidate-fixture-unproven-live-agent"].exists)
        XCTAssertFalse(app.staticTexts["plan mode"].exists)
        app.buttons["agent-center-v2-more"].tap()
        XCTAssertFalse(app.buttons["agent-center-v2-interrupt"].exists)
        app.buttons["agent-center-v2-info"].tap()
        XCTAssertTrue(app.staticTexts["claude · opus"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["plan mode"].exists)
        XCTAssertTrue(app.staticTexts["tessera · fix/files-flicker"].exists)
        XCTAssertTrue(app.staticTexts["62% ctx"].exists)
        XCTAssertTrue(app.staticTexts["$1.24"].exists)
        app.buttons["agent-center-v2-info-close"].tap()
        XCTAssertTrue(app.staticTexts["Investigate the files panel flicker and make a plan."].exists)
        XCTAssertTrue(app.staticTexts["I found a context-menu backdrop transition that needs an opaque backstop."].exists)
        let toolRun = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-tool-run-")).firstMatch
        XCTAssertTrue(toolRun.exists)
        XCTAssertEqual(toolRun.value as? String, "Collapsed")
        XCTAssertFalse(app.staticTexts["Tessera/Files/FilesPanelView.swift"].exists, "Raw arguments stay behind disclosure")
        toolRun.tap()
        XCTAssertTrue(app.staticTexts["Thought"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Read FilesPanelView.swift"].firstMatch.exists)
        toolRun.tap()
        XCTAssertFalse(app.staticTexts["Tessera/Files/FilesPanelView.swift"].exists)
        XCTAssertTrue(app.staticTexts["Workflow"].exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "examining iOS menu timing · Explore")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["capture a reproducer"].exists)
        XCTAssertTrue(app.staticTexts["verify context-menu timing"].exists)

        app.buttons["agent-center-v2-new"].tap()
        XCTAssertTrue(app.buttons["agent-center-v2-submit-launch"].waitForExistence(timeout: 3))
        app.buttons["Cancel"].tap()

        app.buttons["agent-center-v2-more"].tap()
        app.buttons["agent-center-v2-fork"].tap()
        XCTAssertTrue(app.buttons["agent-center-v2-submit-launch"].waitForExistence(timeout: 3))
        app.buttons["Cancel"].tap()

        app.buttons["agent-center-v2-candidate-fixture-unproven-live-agent"].tap()
        app.buttons["agent-center-v2-identity-notice"].tap()
        let fallbackMessage = "This live agent has no proven provider conversation identity. Transcript history, search, cost, changes, spawn, and fork remain unavailable."
        let fallback = app.staticTexts.matching(
            NSPredicate(format: "label == %@", fallbackMessage)
        ).firstMatch
        XCTAssertTrue(
            fallback.waitForExistence(timeout: 3),
            "V2 degraded live-terminal fallback is missing"
        )
    }

    func testAgentCenterV2HarnessCoversLoadingAndCompactUrgentFallback() throws {
        try requireVisualCaptureRun()
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "loading"
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-list"]
            .waitForExistence(timeout: 8), "V2 loading list is missing")
        XCTAssertEqual(app.searchFields["Search all transcripts"].value as? String, "files")
        XCTAssertTrue(app.staticTexts["Transcript Matches"].exists)
        XCTAssertTrue(app.activityIndicators.firstMatch.exists, "V2 search loading indicator is missing")

        app.terminate()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "compact"
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-list"]
            .waitForExistence(timeout: 8), "V2 compact list is missing")
        XCTAssertTrue(app.buttons["agent-center-v2-new-fab"].exists, "V2 compact toolbar launch action is missing")
        let row = app.buttons["agent-center-v2-thread-claude-thread-visual"]
        row.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Open Terminal to Answer"].waitForExistence(timeout: 3))
        app.tap()
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-detail"]
            .waitForExistence(timeout: 3), "V2 compact detail did not open")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 3), "V2 compact list did not return")
        XCTAssertFalse(app.buttons["Open Terminal to Answer"].exists, "Waiting rows do not grow answer buttons")

        app.terminate()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "integration"
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["agent-center-v2-thread-list"]
            .waitForExistence(timeout: 8), "V2 integration fixture list is missing")
        XCTAssertFalse(
            app.descendants(matching: .any)["agent-center-v2-integration-status"].exists,
            "Host integration repair must not be rendered inside Agent Center",
        )
    }

    func testAgentCenterV2HarnessCoversErrorTraitsAndKeyboardFocus() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "error"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE"] = "dark"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE"] = "accessibility3"
        app.launch()

        let fixture = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-center-v2-fixture|")
        ).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 8), "V2 fixture state is missing")
        assertFixtureState(
            fixture,
            contains: "scene=error;appearance=dark;dynamicType=accessibility3",
            message: "V2 error fixture did not apply its dark Dynamic Type traits"
        )
        XCTAssertTrue(app.alerts["Agent Center"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["The transcript source changed. Open Terminal to continue safely."].exists)
        app.alerts["Agent Center"].buttons["OK"].tap()

        app.terminate()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "primary"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE"] = "light"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE"] = "standard"
        app.launch()

        XCTAssertTrue(fixture.waitForExistence(timeout: 8), "V2 light fixture state is missing")
        assertFixtureState(
            fixture,
            contains: "scene=primary;appearance=light;dynamicType=standard;focus=action",
            message: "V2 fixture did not expose the prompt action focus"
        )
        app.buttons["agent-center-v2-thread-codex-thread-visual"].tap()
        assertFixtureState(fixture, contains: "focus=list", message: "Selecting a row did not move V2 keyboard focus to the list")
        app.buttons["agent-center-v2-thread-claude-thread-visual"].tap()
        let composer = app.descendants(matching: .any)["agent-center-v2-composer"].firstMatch
        XCTAssertEqual(composer.label, "Answer above, or type to redirect")
        composer.tap()
        assertFixtureState(fixture, contains: "focus=composer", message: "Composer focus did not reach the V2 keyboard focus model")
    }

    func testWaitForLiveScrollReady() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.activate()
        let status = app.descendants(matching: .any)["live-scroll-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        let ready = NSPredicate(format: "value == %@", "ready")
        let expectation = XCTNSPredicateExpectation(predicate: ready, object: status)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 55),
            .completed,
            "live scroll harness did not become ready; value=\(String(describing: status.value))"
        )
        waitForLiveScrollInitialRenderFence(in: app)
        usleep(1_500_000)
    }

    /// Presentation fence for captures that launch the live-session harness
    /// outside XCTest. Remote tmux geometry can settle while the app is still
    /// covering its not-yet-hydrated pane with the launch shield, so geometry
    /// alone is not safe evidence that a terminal is on screen.
    func testWaitForLiveScrollTerminalPresentation() throws {
        try requireVisualCaptureRun()
        let app = XCUIApplication()
        app.activate()

        waitForLiveScrollTerminalPresentation(in: app)
    }

    /// Phone-only presentation fence for P1. A brand-new simulator may put the
    /// system QuickPath tutorial over the first software keyboard. Clear that
    /// one-time sheet and prove the real keyboard is present before simctl
    /// captures the Metal-backed terminal surface.
    func testWaitForLiveScrollPhoneKeyboardPresentation() throws {
        try requireVisualCaptureRun()
        let app = XCUIApplication()
        app.activate()

        waitForLiveScrollTerminalPresentation(in: app)
        dismissQuickPathTutorialIfNeeded(in: app)
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 8),
            "phone software keyboard was not presented"
        )
        dismissDisposableSimulatorSystemBannerIfNeeded(returningTo: app)
        XCTAssertFalse(
            quickPathTutorial(in: app).exists,
            "QuickPath tutorial remained over the keyboard after the presentation fence"
        )
        // The capture script screenshots the device right after this probe
        // returns; the phone must still show the app, its keyboard, and a
        // hittable terminal, not whatever a system gesture may have opened.
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 5),
            "the app is not frontmost at the end of the phone keyboard probe"
        )
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the software keyboard was lost")
        let terminal = app.descendants(matching: .any)["live-scroll-terminal"]
        XCTAssertTrue(terminal.exists && terminal.isHittable, "the focused terminal is no longer hittable")
    }

    private func waitForLiveScrollTerminalPresentation(in app: XCUIApplication) {

        let status = app.descendants(matching: .any)["live-scroll-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        let ready = NSPredicate(format: "value == %@", "ready")
        let readyExpectation = XCTNSPredicateExpectation(predicate: ready, object: status)
        XCTAssertEqual(
            XCTWaiter.wait(for: [readyExpectation], timeout: 55),
            .completed,
            "live scroll harness did not finish its first pane render; value=\(String(describing: status.value))"
        )
        waitForLiveScrollInitialRenderFence(in: app)

        let terminal = app.descendants(matching: .any)["live-scroll-terminal"]
        let presented = NSPredicate { _, _ in
            terminal.exists
                && terminal.isHittable
                && terminal.frame.width >= 250
                && terminal.frame.height >= 250
        }
        let presentationExpectation = XCTNSPredicateExpectation(
            predicate: presented,
            object: terminal
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [presentationExpectation], timeout: 15),
            .completed,
            "focused terminal pane was not visibly presented; frame=\(terminal.frame), hittable=\(terminal.isHittable)"
        )
    }

    private func dismissQuickPathTutorialIfNeeded(in app: XCUIApplication) {
        let tutorialCopy = quickPathTutorial(in: app)
        guard tutorialCopy.waitForExistence(timeout: 2) else { return }

        // The sheet can ignore a tap that lands while the keyboard is still
        // settling (seen once in P1 with show edges); tap again, up to three
        // times, before judging it.
        let dismissed = NSPredicate(format: "exists == false")
        var result = XCTWaiter.Result.timedOut
        var taps = 0
        for _ in 0..<3 {
            let keyboardContinue = app.keyboards.buttons["Continue"].firstMatch
            let continueButton = keyboardContinue.exists
                ? keyboardContinue
                : app.buttons["Continue"].firstMatch
            guard continueButton.waitForExistence(timeout: 2) else { break }
            continueButton.tap()
            taps += 1
            let expectation = XCTNSPredicateExpectation(predicate: dismissed, object: tutorialCopy)
            result = XCTWaiter.wait(for: [expectation], timeout: 3)
            if result == .completed { break }
        }
        XCTAssertGreaterThan(taps, 0, "QuickPath tutorial appeared without its Continue button")
        XCTAssertEqual(result, .completed, "QuickPath tutorial did not dismiss after \(taps) taps")
    }

    /// A newly created iOS 26 simulator can post this one-time SpringBoard
    /// bulletin while the keyboard probe is running. It is not app output and
    /// otherwise obscures the terminal pixels that P1 is meant to grade.
    ///
    /// The swipe that dismisses it can land as a tap while the banner is still
    /// animating in; SpringBoard then opens the bulletin in Settings (Apple
    /// Intelligence & Siri) on top of the app. Either way the probe ends with
    /// Settings gone and the app frontmost again, so the capture that follows
    /// grades terminal pixels rather than a Settings page.
    private func dismissDisposableSimulatorSystemBannerIfNeeded(returningTo app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let banner = springboard.staticTexts["Ready for Apple Intelligence"].firstMatch
        if banner.waitForExistence(timeout: 2) {
            banner.swipeUp()
            let dismissed = NSPredicate(format: "exists == false")
            let expectation = XCTNSPredicateExpectation(predicate: dismissed, object: banner)
            XCTAssertEqual(
                XCTWaiter.wait(for: [expectation], timeout: 5),
                .completed,
                "system setup notification remained over the P1 terminal capture"
            )
        }

        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        if settings.state == .runningForeground {
            settings.terminate()
        }
        if app.state != .runningForeground {
            app.activate()
            XCTAssertTrue(
                app.wait(for: .runningForeground, timeout: 5),
                "the app did not return to the foreground after the system banner"
            )
        }
    }

    private func quickPathTutorial(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(
            NSPredicate(
                format: "label CONTAINS %@",
                "Speed up your typing by sliding your finger across the letters"
            )
        ).firstMatch
    }

    private func assertFixtureState(
        _ fixture: XCUIElement,
        contains value: String,
        message: String
    ) {
        let expected = NSPredicate(format: "identifier CONTAINS %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: expected, object: fixture)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 3), .completed, message)
    }

    func testLiveFirstFlickMomentum() throws {
        try requireVisualCaptureRun()
        let app = readyLiveScrollApp()
        let distance = CGFloat(Double(ProcessInfo.processInfo.environment["TESSERA_FLICK_DISTANCE"] ?? "900") ?? 900)
        let input = ProcessInfo.processInfo.environment["TESSERA_FLICK_INPUT"] ?? "pointer"
        func flick() {
            if input == "touch" { liveTerminal(in: app).swipeDown() }
            else if input == "diagonal" {
                let terminal = liveTerminal(in: app)
                terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.35))
                    .press(forDuration: 0.05, thenDragTo: terminal.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.85, dy: 0.55)))
            }
            else { scrollLiveTerminal(in: app, deltaY: -distance) }
        }
        // Every milestone waits for the lane's capture: its three screenshot
        // candidates outlast the two-second settle, so an unheld second flick
        // landed inside the "first settled" capture.
        mark("flick-before")
        holdForExternalCapture()
        flick()
        mark("flick-first-return")
        holdForExternalCapture()
        usleep(2_000_000)
        mark("flick-first-settled")
        holdForExternalCapture()
        flick()
        mark("flick-second-return")
        holdForExternalCapture()
        usleep(2_000_000)
        mark("flick-second-settled")
        holdForExternalCapture()
    }

    func testLivePrimaryScrollRoundTrip() throws {
        try requireVisualCaptureRun()
        let app = readyLiveScrollApp()
        mark("primary-before")
        usleep(1_500_000)
        app.scroll(byDeltaX: 0, deltaY: -900)
        usleep(2_500_000)
        mark("primary-history")
        usleep(1_250_000)
        app.scroll(byDeltaX: 0, deltaY: 1_200)
        usleep(2_000_000)
        mark("primary-restored")
        usleep(1_250_000)
    }

    func testLiveAltScreenScrollRoundTrip() throws {
        try requireVisualCaptureRun()
        let app = readyLiveScrollApp()
        mark("alt-before")
        usleep(750_000)
        app.scroll(byDeltaX: 0, deltaY: -300)
        usleep(1_500_000)
        mark("alt-moved")
        usleep(1_000_000)
        app.scroll(byDeltaX: 0, deltaY: 300)
        usleep(1_500_000)
        mark("alt-restored")
        usleep(1_250_000)
    }

    /// S13: finger drags on a primary screen reach the whole history and come
    /// back, graded by the fixture rows the DEBUG harness reports on screen.
    /// A slow drag reveals history, flicks reach the oldest row, flicks return
    /// to the live tail where the fixture heartbeat must move again, and a
    /// second drag reveals history once more.
    func testLiveTouchPrimaryHistory() throws {
        try requireVisualCaptureRun()
        let app = waitForLiveScrollApp()
        XCTAssertGreaterThan(liveTerminal(in: app).frame.height, 200)
        // 0: the local buffer has no complete history (plain mosh), so the
        // oldest loaded row is enough.
        let oldestRow = Int(ProcessInfo.processInfo.environment["TESSERA_TOUCH_HISTORY_OLDEST_ROW"] ?? "1") ?? 1
        func log(_ stage: String, _ rows: VisibleFixtureRows) {
            print("TESSERA_TOUCH_ROWS \(stage) \(rows)")
        }

        let start = waitForFixtureRows(in: app, timeout: 60) { $0.atTail && $0.high != nil && $0.tick != nil }
        log("start", start)
        XCTAssertTrue(start.atTail && start.high != nil, "the fixture rows never reached the live tail: \(start)")
        XCTAssertTrue(heartbeatAdvances(in: app, from: start), "the heartbeat never moved at the live tail")
        mark("touch-history-before")
        holdForExternalCapture()

        let before = visibleFixtureRows(in: app)
        fingerDragVisibleLiveTerminal(in: app, from: 0.2, to: 0.8, fast: false)
        let revealed = settledFixtureRows(in: app, from: waitForFixtureRows(in: app, timeout: 10) { rows in
            guard let high = rows.high, let beforeHigh = before.high else { return false }
            return high < beforeHigh
        })
        log("revealed", revealed)
        XCTAssertLessThan(revealed.high ?? .max, before.high ?? 0, "a finger drag did not reveal earlier rows: \(revealed)")
        mark("touch-history-revealed")
        holdForExternalCapture()

        // The pane kept ticking during the hold and printed the lane's burst
        // of new lines (TESSERA_TOUCH_HISTORY_BURST_LINES). Where those lines
        // reach this terminal, wait until they have. The lane grades whether
        // the reader stayed on the rows it was reading.
        let burst = Int(ProcessInfo.processInfo.environment["TESSERA_TOUCH_HISTORY_BURST_LINES"] ?? "0") ?? 0
        if burst > 0, let lines = revealed.lines {
            waitForFixtureRows(in: app, timeout: 6) { ($0.lines ?? 0) >= lines + burst }
        }
        var oldest = settledFixtureRows(in: app, from: visibleFixtureRows(in: app))
        log("held", oldest)
        var unchanged = 0
        for flick in 1...150 {
            if oldestRow > 0, oldest.low == oldestRow { break }
            if oldestRow == 0, oldest.atTop, unchanged >= 3 { break }
            fingerDragVisibleLiveTerminal(in: app, from: 0.15, to: 0.85, fast: true)
            usleep(1_200_000)
            let next = visibleFixtureRows(in: app)
            unchanged = next.raw == oldest.raw ? unchanged + 1 : 0
            oldest = next
            log("up-\(flick)", oldest)
            if unchanged >= 8 { break }
        }
        if oldestRow > 0 {
            XCTAssertEqual(oldest.low, oldestRow, "finger flicks did not reach the oldest row: \(oldest)")
        } else {
            XCTAssertTrue(oldest.atTop, "finger flicks did not reach the oldest loaded row: \(oldest)")
        }
        mark("touch-history-oldest")
        holdForExternalCapture()

        var tail = visibleFixtureRows(in: app)
        for flick in 1...150 {
            if tail.atTail, tail.high == start.high { break }
            fingerDragVisibleLiveTerminal(in: app, from: 0.85, to: 0.15, fast: true)
            usleep(1_200_000)
            tail = visibleFixtureRows(in: app)
            log("down-\(flick)", tail)
        }
        tail = waitForFixtureRows(in: app, timeout: 5) { $0.atTail && $0.tick != nil }
        log("tail", tail)
        XCTAssertTrue(tail.atTail, "finger flicks did not return to the live tail: \(tail)")
        XCTAssertTrue(heartbeatAdvances(in: app, from: tail), "live output did not resume at the tail: \(tail)")
        mark("touch-history-tail")
        holdForExternalCapture()

        // Returning to the tail must not latch the reveal off.
        let tailRows = visibleFixtureRows(in: app)
        fingerDragVisibleLiveTerminal(in: app, from: 0.2, to: 0.8, fast: false)
        let again = waitForFixtureRows(in: app, timeout: 10) { rows in
            guard let high = rows.high, let tailHigh = tailRows.high else { return false }
            return high < tailHigh
        }
        log("reentered", again)
        XCTAssertLessThan(again.high ?? .max, tailRows.high ?? 0, "a second finger drag did not reveal history: \(again)")
        mark("touch-history-reentered")
        holdForExternalCapture()

        fingerDragVisibleLiveTerminal(in: app, from: 0.8, to: 0.2, fast: false)
        var final = waitForFixtureRows(in: app, timeout: 5) { $0.atTail }
        for _ in 1...10 where !final.atTail {
            fingerDragVisibleLiveTerminal(in: app, from: 0.85, to: 0.15, fast: true)
            final = waitForFixtureRows(in: app, timeout: 3) { $0.atTail }
        }
        log("final", final)
        XCTAssertTrue(final.atTail, "the second reveal did not return to the live tail: \(final)")
        XCTAssertTrue(heartbeatAdvances(in: app, from: final), "live output did not resume after the second reveal: \(final)")
        mark("touch-history-final")
        holdForExternalCapture()
    }

    func testLiveScrollVisualSequence() throws {
        try requireVisualCaptureRun()
        let app = waitForLiveScrollApp()
        XCTAssertGreaterThan(liveTerminal(in: app).frame.height, 200)
        // S12 drives htop and Vim with finger drags and taps. mosh+tmux
        // learns that they are full-screen only from the tmux pane state,
        // never from the relayed screen, and there the harness also keeps
        // their mouse modes off the surface. The lane keeps the keyboard up,
        // so a tap clicks instead of only focusing.
        let touch = ProcessInfo.processInfo.environment["TESSERA_LIVE_SCROLL_INPUT"] == "touch"
        func scrollProgram(_ deltaY: CGFloat) {
            if touch { dragLiveTerminal(in: app, deltaY: deltaY) }
            else { scrollLiveTerminal(in: app, deltaY: deltaY) }
        }

        mark("primary-before")
        holdForExternalCapture()
        scrollLiveTerminal(in: app, deltaY: -900)
        usleep(2_500_000)
        mark("primary-moved")
        holdForExternalCapture()
        scrollLiveTerminal(in: app, deltaY: 1_200)
        usleep(2_000_000)
        mark("primary-restored")
        holdForExternalCapture()

        mark("htop-before")
        holdForExternalCapture()
        scrollProgram(900)
        usleep(1_500_000)
        mark("htop-moved")
        holdForExternalCapture()
        scrollProgram(-900)
        usleep(1_500_000)
        mark("htop-restored")
        holdForExternalCapture()
        if touch {
            // A tap below the restored selection must select that process.
            tapVisibleLiveTerminal(in: app, fraction: 0.6, event: "htop-tapped")
            usleep(1_500_000)
            mark("htop-tapped")
            holdForExternalCapture()
        }
        // The lane ends htop after its last htop frame. Plain mosh cannot
        // report that Vim is up, so leave it paint time before the baseline;
        // the other transports' lanes also hold vim-before until Vim is up.
        usleep(touch ? 4_500_000 : 9_000_000)

        mark("vim-before")
        holdForExternalCapture()
        // Use the same asymmetric magnitude strategy as the primary-screen
        // round trip. Smaller symmetric wheel bursts can be swallowed by Vim
        // or fail to overcome the preceding synthesized gesture on the
        // simulator, yielding a no-op/continued-direction evidence frame even
        // though the forwarding path is live.
        scrollProgram(900)
        usleep(1_500_000)
        mark("vim-moved")
        holdForExternalCapture()
        scrollProgram(-1_200)
        usleep(1_500_000)
        mark("vim-restored")
        holdForExternalCapture()
        guard touch else { return }
        // Wheel scrolling leaves Vim's cursor on a window edge, so a click
        // in the middle of the visible rows must move it there. The lane
        // reads the pane cursor before acknowledging vim-tap-before and again
        // after vim-tapped, and grades it against the logged tap.
        mark("vim-tap-before")
        holdForExternalCapture()
        tapVisibleLiveTerminal(in: app, fraction: 0.5, event: "vim-tapped")
        usleep(1_500_000)
        mark("vim-tapped")
        holdForExternalCapture()
    }

    /// Lifecycle driver for the inline tmux foreground-repaint regression.
    /// The external simctl recorder is the oracle because SwiftTerm renders
    /// through CAMetalLayer and XCUIScreenshot sees a black surface.
    func testLiveTmuxForegroundRefresh() throws {
        try requireVisualCaptureRun()
        let app = waitForLiveScrollApp()
        XCTAssertGreaterThan(liveTerminal(in: app).frame.height, 200)

        let status = app.descendants(matching: .any)["live-scroll-status"]
        mark("foreground-before-background")
        usleep(1_500_000)
        XCUIDevice.shared.press(.home)
        let leftForeground = NSPredicate { _, _ in
            app.state != .runningForeground
        }
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: leftForeground, object: app)],
                timeout: 5
            ),
            .completed,
            "Home did not move Tessera out of the foreground"
        )
        XCTAssertNotEqual(
            app.state,
            .notRunning,
            "Tessera terminated instead of entering a background state"
        )
        mark("foreground-backgrounded")
        usleep(1_500_000)

        let activationStarted = Date()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        mark("foreground-activated")
        let live = NSPredicate(format: "value BEGINSWITH %@", "foreground-live")
        XCTAssertEqual(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: live, object: status)],
                timeout: 10
            ),
            .completed,
            "post-activation bytes did not traverse tmux into the rendered terminal"
        )
        let recoveryLatency = Date().timeIntervalSince(activationStarted)
        XCTAssertLessThan(
            recoveryLatency,
            4.0,
            "foreground recovery did not return Tessera and live tmux output promptly"
        )
        // Foreground metadata can remain empty while the control channel
        // recovers. Keep the recording alive through the controller's full
        // retry window so a delayed history replay cannot hide after teardown.
        usleep(20_000_000)
        XCTAssertGreaterThan(liveTerminal(in: app).frame.height, 200)
        guard let probeValue = status.value as? String,
              let feedCountField = probeValue.components(separatedBy: "|")
                .first(where: { $0.hasPrefix("feed-count=") }),
              let feedCount = Int(feedCountField.dropFirst("feed-count=".count)),
              let totalFeedField = probeValue.components(separatedBy: "|")
                .first(where: { $0.hasPrefix("total-feed=") }),
              let totalFeed = Int(totalFeedField.dropFirst("total-feed=".count)),
              let maxFeedText = probeValue.components(separatedBy: "max-feed=").last,
              let maxFeed = Int(maxFeedText)
        else {
            XCTFail("invalid foreground probe status: \(String(describing: status.value))")
            return
        }
        print("TESSERA_FOREGROUND_PROBE \(probeValue)")
        XCTAssertLessThanOrEqual(
            feedCount,
            4,
            "foreground recovery presented queued tmux redraws as separate visible feed steps (max-feed=\(maxFeed))"
        )
        XCTAssertLessThan(
            maxFeed,
            100_000,
            "foreground recovery replayed an unbounded redraw batch"
        )
        XCTAssertLessThan(
            totalFeed,
            150_000,
            "foreground recovery fed too much retained redraw data instead of the authoritative viewport"
        )
        mark("foreground-settled")
        usleep(1_500_000)
    }

    func testTmuxWindowOrderingDragAndMenu() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_TMUX_WINDOW_LIST_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_TMUX_WINDOW_REORDER_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launch()
        let order = app.descendants(matching: .any)["tmux-window-order-value"]
        XCTAssertTrue(order.waitForExistence(timeout: 10))
        func capture(_ label: String) {
            holdForWindowOrderCapture(label)
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "tmux-order-" + label
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let baseline = (1...15).map { "@\($0)" }
        XCTAssertEqual(order.value as? String, baseline.joined(separator: ","))
        let overflow = app.buttons["tmux-tab-overflow"]
        XCTAssertTrue(overflow.waitForExistence(timeout: 5))
        overflow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["tmux-window-list-1-row"].firstMatch.waitForExistence(timeout: 5))
        // The popover may initially reveal either end while layout settles.
        // Existence does not imply visibility in its scroll view.
        Thread.sleep(forTimeInterval: 0.5)
        let visibleIDs = (1...15).filter {
            app.descendants(matching: .any)["tmux-window-list-\($0)-row"].firstMatch.isHittable
        }
        XCTAssertGreaterThanOrEqual(visibleIDs.count, 4)
        guard visibleIDs.count >= 4 else { return }
        let sourceID = visibleIDs[visibleIDs.count / 2 - 1]
        let targetID = visibleIDs[visibleIDs.count / 2 + 1]
        let source = app.descendants(matching: .any)["tmux-window-list-\(sourceID)-row"].firstMatch
        let target = app.descendants(matching: .any)["tmux-window-list-\(targetID)-row"].firstMatch
        XCTAssertTrue(source.isHittable)
        XCTAssertTrue(target.isHittable)
        capture("before-drag")
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
            .press(forDuration: 0.32, thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.9)))
        var expected = baseline
        expected.remove(at: sourceID - 1)
        expected.insert("@\(sourceID)", at: targetID - 1)
        XCTAssertTrue(order.waitForExistence(timeout: 3))
        let reordered = NSPredicate(format: "value == %@", expected.joined(separator: ","))
        expectation(for: reordered, evaluatedWith: order)
        waitForExpectations(timeout: 8)
        XCTAssertEqual(app.descendants(matching: .any)["tmux-window-active-value"].value as? String, "@15")

        capture("after-drag")

        // Hold still opens a menu; an explicit action uses the same shared plan.
        source.press(forDuration: 0.85)
        let moveStart = app.buttons["Move to Start"].firstMatch
        XCTAssertTrue(moveStart.waitForExistence(timeout: 4))
        capture("menu")
        moveStart.tap()
        expected.removeAll { $0 == "@\(sourceID)" }
        expected.insert("@\(sourceID)", at: 0)
        expectation(for: NSPredicate(format: "value == %@", expected.joined(separator: ",")), evaluatedWith: order)
        waitForExpectations(timeout: 8)
        XCTAssertEqual(app.descendants(matching: .any)["tmux-window-active-value"].value as? String, "@15")
    }

    func testTmuxWindowOrderingStrip() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_TMUX_WINDOW_LIST_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_TMUX_WINDOW_REORDER_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launch()
        let order = app.descendants(matching: .any)["tmux-window-order-value"]
        XCTAssertTrue(order.waitForExistence(timeout: 10))
        let source = app.descendants(matching: .any)["tmux-window-8-tab"].firstMatch
        let target = app.descendants(matching: .any)["tmux-window-9-tab"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue(target.isHittable)
        // Let the initial active-tab reveal settle before measuring scrolling.
        Thread.sleep(forTimeInterval: 1)
        // A quick pan must actually scroll, not merely avoid a mutation.
        let sourceXBeforePan = source.frame.midX
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.86))
            .press(forDuration: 0.02, thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.86)))
        XCTAssertEqual(order.value as? String, (1...15).map { "@\($0)" }.joined(separator: ","))
        XCTAssertGreaterThan(source.frame.midX - sourceXBeforePan, 8, "Quick pan did not scroll the strip")
        XCTAssertTrue(source.isHittable)
        XCTAssertTrue(target.isHittable)
        let before = XCTAttachment(screenshot: app.screenshot())
        holdForWindowOrderCapture("strip-before")
        before.name = "tmux-order-strip-before"
        before.lifetime = .keepAlways
        add(before)
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
            .press(forDuration: 0.32, thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: 24, dy: 0)))
        let expected = (1...7).map { "@\($0)" } + ["@9", "@8"] + (10...15).map { "@\($0)" }
        expectation(for: NSPredicate(format: "value == %@", expected.joined(separator: ",")), evaluatedWith: order)
        waitForExpectations(timeout: 8)
        XCTAssertEqual(app.descendants(matching: .any)["tmux-window-active-value"].value as? String, "@15")
        let after = XCTAttachment(screenshot: app.screenshot())
        holdForWindowOrderCapture("strip-after")
        after.name = "tmux-order-strip-after"
        after.lifetime = .keepAlways
        add(after)
    }

    func testTmuxWindowOrderingCompact() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_IPHONE_SESSION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_TMUX_WINDOW_REORDER_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_STATIC_RINGS"] = "1"
        app.launch()
        let order = app.descendants(matching: .any)["tmux-window-order-value"]
        XCTAssertTrue(order.waitForExistence(timeout: 10))
        XCTAssertEqual(order.value as? String, "@1,@2,@3")
        dismissQuickPathTutorialIfNeeded(in: app)
        let source = app.descendants(matching: .any)["command-palette-window-1-reorder"].firstMatch
        let target = app.descendants(matching: .any)["command-palette-window-2-reorder"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue(target.exists)
        let before = XCTAttachment(screenshot: app.screenshot())
        holdForWindowOrderCapture("compact-before")
        before.name = "tmux-order-compact-before"
        before.lifetime = .keepAlways
        add(before)
        // The handle's hold recognizes at 0.28 s; a 0.32 s hold let a loaded
        // run deliver the drag first. Nothing else on the handle competes
        // with a longer hold.
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.6, thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        expectation(for: NSPredicate(format: "value == %@", "@2,@1,@3"), evaluatedWith: order)
        waitForExpectations(timeout: 8)
        XCTAssertEqual(app.descendants(matching: .any)["tmux-window-active-value"].value as? String, "@1")
        XCTAssertTrue(app.descendants(matching: .any)["command-palette-window-1-reorder"].waitForExistence(timeout: 5))
        let after = XCTAttachment(screenshot: app.screenshot())
        holdForWindowOrderCapture("compact-after")
        after.name = "tmux-order-compact-after"
        after.lifetime = .keepAlways
        add(after)
        let row = app.descendants(matching: .any)["tmux-window-@1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).press(forDuration: 0.85)
        let moveStart = app.buttons["Move to Start"].firstMatch
        XCTAssertTrue(moveStart.waitForExistence(timeout: 4))
        holdForWindowOrderCapture("compact-menu")
        moveStart.tap()
        expectation(for: NSPredicate(format: "value == %@", "@1,@2,@3"), evaluatedWith: order)
        waitForExpectations(timeout: 8)
        let query = app.textFields["Switch session, window or agent"]
        XCTAssertTrue(query.waitForExistence(timeout: 3))
        query.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(query.isHittable)
        holdForWindowOrderCapture("compact-keyboard")
        app.scrollViews["command-palette-results"].swipeUp()
        XCTAssertTrue(app.descendants(matching: .any)["tmux-window-@3"].firstMatch.isHittable)
        holdForWindowOrderCapture("compact-scrolled")
    }

    func testTmuxWindowCloseControls() throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_TMUX_WINDOW_CLOSE_HARNESS"] = "1"
        app.launch()

        XCTAssertTrue(
            app.descendants(matching: .any)["tmux-window-close-harness"]
                .waitForExistence(timeout: 8)
        )
        let singleClose = app.buttons["tmux-window-1-close"]
        let splitClose = app.buttons["tmux-window-2-close"]
        let zoomedSplitClose = app.buttons["tmux-window-3-close"]
        XCTAssertTrue(singleClose.exists, "single-pane tab is missing its X")
        XCTAssertTrue(splitClose.exists, "split tab is missing its X")
        XCTAssertTrue(zoomedSplitClose.exists, "zoomed split tab is missing its X")

        // Regression: a freshly-created window (bare %window-add, layout not
        // hydrated yet) is single-pane and must close without the spurious
        // "pane information still loading" confirmation. Close it first: any
        // other close refreshes the window list, which hydrates it.
        let freshClose = app.buttons["tmux-window-4-close"]
        XCTAssertTrue(freshClose.waitForExistence(timeout: 3), "fresh un-hydrated tab is missing its X")
        freshClose.tap()
        XCTAssertTrue(
            freshClose.waitForNonExistence(timeout: 3),
            "fresh single-pane X should close immediately without confirmation"
        )
        XCTAssertFalse(app.buttons["Close Window"].exists)
        XCTAssertFalse(app.buttons["Cancel"].exists)

        singleClose.tap()
        XCTAssertTrue(
            singleClose.waitForNonExistence(timeout: 3),
            "single-pane X should close immediately without confirmation"
        )
        XCTAssertFalse(app.buttons["Close Window"].exists)

        splitClose.tap()
        var destructive = app.buttons["Close All 2 Panes"]
        XCTAssertTrue(
            destructive.waitForExistence(timeout: 3),
            "split-window X did not require confirmation"
        )
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "contains 2 panes")
            ).firstMatch.exists,
            "confirmation does not disclose the split pane count"
        )
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(splitClose.exists, "cancelling must preserve the split window")

        splitClose.tap()
        destructive = app.buttons["Close All 2 Panes"]
        XCTAssertTrue(destructive.waitForExistence(timeout: 3))
        destructive.tap()
        XCTAssertTrue(
            splitClose.waitForNonExistence(timeout: 3),
            "confirming must close the targeted split window"
        )

        zoomedSplitClose.tap()
        XCTAssertTrue(
            app.buttons["Close All 2 Panes"].waitForExistence(timeout: 3),
            "zoom must not hide the second pane from close confirmation"
        )
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(zoomedSplitClose.exists)
    }

    private func readyLiveScrollApp() -> XCUIApplication {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.activate()
        let status = app.descendants(matching: .any)["live-scroll-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        let ready = NSPredicate(format: "value == %@", "ready")
        let expectation = XCTNSPredicateExpectation(predicate: ready, object: status)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 55),
            .completed,
            "live scroll harness did not become ready; value=\(String(describing: status.value))"
        )
        waitForLiveScrollInitialRenderFence(in: app)
        return app
    }

    /// Wire-probe driver: types `TESSERA_KEYPROBE_TEXT` (segments split on
    /// `|`, typed with a short pause between them) into the live harness
    /// terminal through XCTest's hardware-keyboard HID path, so shifted
    /// symbols arrive as real shift+key presses. The remote `keyprobe.py`
    /// pane logs the bytes the app actually put on the wire.
    func testLiveKeyProbeTyping() throws {
        try requireVisualCaptureRun()
        let app = waitForLiveScrollApp()
        let terminal = liveTerminal(in: app)
        terminal.tap()
        usleep(700_000)
        let text = ProcessInfo.processInfo.environment["TESSERA_KEYPROBE_TEXT"] ?? "abc"
        mark("keyprobe-begin")
        for segment in text.components(separatedBy: "|") where !segment.isEmpty {
            // `key:<k>:<mods>` presses one hardware key with modifiers
            // (mods = comma list of shift,control,option,command); anything
            // else is typed as text.
            if segment.hasPrefix("key:") {
                let parts = segment.dropFirst(4).components(separatedBy: ":")
                var flags: XCUIElement.KeyModifierFlags = []
                if parts.count > 1 {
                    for mod in parts[1].components(separatedBy: ",") {
                        switch mod {
                        case "shift": flags.insert(.shift)
                        case "control": flags.insert(.control)
                        case "option": flags.insert(.option)
                        case "command": flags.insert(.command)
                        default: break
                        }
                    }
                }
                app.typeKey(parts[0], modifierFlags: flags)
            } else {
                app.typeText(segment)
            }
            usleep(400_000)
        }
        mark("keyprobe-end")
        usleep(1_500_000)
    }

    /// Selection-stickiness driver: long-presses the live terminal, picks
    /// "Select All" from the edit menu, then holds while the remote pane
    /// keeps printing. External simctl screenshots taken during the hold
    /// are the oracle (SwiftTerm renders on Metal; XCUIScreenshot is black).
    func testLiveSelectAllHold() throws {
        try requireVisualCaptureRun()
        let app = waitForLiveScrollApp()
        let terminal = liveTerminal(in: app)
        terminal.tap()
        usleep(500_000)
        terminal.press(forDuration: 1.2)
        usleep(800_000)
        mark("select-menu-shown")
        let itemName = ProcessInfo.processInfo.environment["TESSERA_SELECTION_MENU_ITEM"] ?? "Select All"
        let selectAll = app.menuItems[itemName].exists
            ? app.menuItems[itemName]
            : app.buttons[itemName]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 4), "\(itemName) menu item did not appear")
        selectAll.tap()
        usleep(600_000)
        mark("selected")
        let holdSeconds = Int(ProcessInfo.processInfo.environment["TESSERA_SELECTION_HOLD_SECONDS"] ?? "8") ?? 8
        usleep(UInt32(holdSeconds) * 1_000_000)
        mark("hold-end")
    }

    private func waitForLiveScrollApp() -> XCUIApplication {
        // Phones are mostly held upright; a lane can keep them portrait.
        XCUIDevice.shared.orientation =
            ProcessInfo.processInfo.environment["TESSERA_LIVE_SCROLL_PORTRAIT"] == "1"
                ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.activate()
        let status = app.descendants(matching: .any)["live-scroll-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        let ready = NSPredicate(format: "value == %@", "ready")
        let expectation = XCTNSPredicateExpectation(predicate: ready, object: status)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 55),
            .completed,
            "live scroll harness did not become ready; value=\(String(describing: status.value))"
        )
        waitForLiveScrollInitialRenderFence(in: app)
        usleep(8_000_000)
        return app
    }

    /// Plain SSH/Mosh never create a control-mode renderer, so they explicitly
    /// report `not-required`. Tmux modes can only reach this fence through
    /// the actual `TmuxController.isInitialRenderReady` observation in the
    /// DEBUG live-session harness; registry readiness alone can be advanced
    /// by its launch watchdog.
    private func waitForLiveScrollInitialRenderFence(in app: XCUIApplication) {
        let initialRender = app.descendants(matching: .any)["live-scroll-initial-render"]
        XCTAssertTrue(
            initialRender.waitForExistence(timeout: 8),
            "live scroll initial-render fence is missing"
        )
        let renderedOrNotRequired = NSPredicate(
            format: "value == %@ OR value == %@",
            "ready",
            "not-required"
        )
        let expectation = XCTNSPredicateExpectation(
            predicate: renderedOrNotRequired,
            object: initialRender
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 55),
            .completed,
            "tmux initial render did not complete; value=\(String(describing: initialRender.value))"
        )
    }

    private func liveTerminal(in app: XCUIApplication) -> XCUIElement {
        let terminal = app.descendants(matching: .any)["live-scroll-terminal"]
        // waitForExistence spends about a second even on a present element,
        // twice per S13 flick.
        if terminal.exists { return terminal }
        XCTAssertTrue(
            terminal.waitForExistence(timeout: 5),
            "production terminal is not exposed by the live scroll harness"
        )
        return terminal
    }

    private func scrollLiveTerminal(in app: XCUIApplication, deltaY: CGFloat) {
        // Reacquire for every gesture. The DEBUG harness retags mosh's revealed
        // capture-pane TerminalView when it replaces the shared live surface.
        let terminal = liveTerminal(in: app)
        XCTAssertGreaterThan(terminal.frame.height, 200)
        terminal.scroll(byDeltaX: 0, deltaY: deltaY)
    }

    private func dragLiveTerminal(in app: XCUIApplication, deltaY: CGFloat) {
        // A pointer scroll's negative delta reveals earlier rows; a finger
        // does that by dragging down. Hold at the end so release inertia
        // cannot blur the milestone. The full grid can extend above the
        // screen or under the keyboard; aim within its visible rows.
        let (from, to): (CGFloat, CGFloat) = deltaY < 0 ? (0.2, 0.8) : (0.8, 0.2)
        fingerDragVisibleLiveTerminal(in: app, from: from, to: to, fast: false)
    }

    /// Taps `fraction` of the way down the terminal rows actually on screen.
    /// With the software keyboard up the grid is shifted above it, partly out
    /// of the window, so a fraction of the element itself can land off screen.
    /// Logs where the tap fell as a fraction of the whole grid.
    private func tapVisibleLiveTerminal(in app: XCUIApplication, fraction: CGFloat, event: String) {
        let band = visibleTerminalBand(in: app)
        let y = band.top + (band.bottom - band.top) * fraction
        let gridFraction = (y - band.grid.minY) / band.grid.height
        band.terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: gridFraction)).tap()
        print(
            "TESSERA_VISUAL_TAP \(event) gridFraction=\(String(format: "%.4f", gridFraction))"
                + " grid=\(band.grid) keyboard=\(band.keyboard) y=\(y)"
        )
    }

    /// The bottom of the floating session bar's buttons. The terminal runs
    /// under the bar, and on an iPhone the bar sits below the status bar and
    /// the Dynamic Island: a flick that starts on the bar's pill never
    /// reaches the terminal. The bar does not move during a test.
    private func sessionBarBottom(in app: XCUIApplication) -> CGFloat? {
        if let measured = measuredSessionBarBottom { return measured }
        let identifiers = ["session-more", "compact-session-switcher", "session-disconnect"]
        let bottom = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", identifiers))
            .allElementsBoundByIndex
            .map(\.frame)
            .filter { !$0.isEmpty }
            .map(\.maxY)
            .max()
        measuredSessionBarBottom = .some(bottom)
        return bottom
    }

    /// The terminal rows actually on screen, clear of the top bar and of a
    /// software keyboard with its key bar.
    private func visibleTerminalBand(
        in app: XCUIApplication
    ) -> (terminal: XCUIElement, grid: CGRect, top: CGFloat, bottom: CGFloat, keyboard: CGRect) {
        let terminal = liveTerminal(in: app)
        let grid = terminal.frame
        var top = max(grid.minY, app.windows.firstMatch.frame.minY) + 44
        if let barBottom = sessionBarBottom(in: app) {
            // The bar's own bottom gap (SessionTopBar.floatBottomInset).
            top = max(top, barBottom + 8)
        }
        var bottom = min(grid.maxY, app.windows.firstMatch.frame.maxY)
        let keyboard = app.keyboards.firstMatch
        let keyboardFrame = keyboard.exists ? keyboard.frame : .null
        if !keyboardFrame.isNull, keyboardFrame.minY > top {
            // Keep clear of the key bar above the keys as well.
            bottom = min(bottom, keyboardFrame.minY - 56)
        }
        if bottom <= top { (top, bottom) = (grid.minY, grid.maxY) }
        return (terminal, grid, top, bottom, keyboardFrame)
    }

    /// A vertical finger drag across the visible rows, from `from` to `to`
    /// (fractions of that band). A fast release leaves momentum behind; a
    /// slow one holds still at the end first.
    private func fingerDragVisibleLiveTerminal(
        in app: XCUIApplication,
        from: CGFloat,
        to: CGFloat,
        fast: Bool
    ) {
        let band = visibleTerminalBand(in: app)
        // A split lane aims at the focused pane rather than the divider.
        let x = ProcessInfo.processInfo.environment["TESSERA_TOUCH_HISTORY_DRAG_X"]
            .flatMap(Double.init).map { CGFloat($0) } ?? 0.5
        func point(_ fraction: CGFloat) -> XCUICoordinate {
            let y = band.top + (band.bottom - band.top) * fraction
            return band.terminal.coordinate(
                withNormalizedOffset: CGVector(dx: x, dy: (y - band.grid.minY) / band.grid.height)
            )
        }
        point(from).press(
            forDuration: fast ? 0.02 : 0.05,
            thenDragTo: point(to),
            withVelocity: fast ? XCUIGestureVelocity(3_000) : XCUIGestureVelocity(600),
            thenHoldForDuration: fast ? 0 : 0.3
        )
        func y(_ fraction: CGFloat) -> Int { Int(band.top + (band.bottom - band.top) * fraction) }
        print(
            "TESSERA_VISUAL_DRAG from=\(y(from)) to=\(y(to)) fast=\(fast ? 1 : 0)"
                + " band=\(Int(band.top))-\(Int(band.bottom)) grid=\(band.grid) keyboard=\(band.keyboard)"
        )
    }

    /// The DEBUG row readout of the gesture target (TESSERA_LIVE_SCROLL_EXPOSE_ROWS).
    private struct VisibleFixtureRows: CustomStringConvertible {
        var low: Int?
        var high: Int?
        var atTop = false
        var atTail = false
        var tick: Int?
        var screen: Int?
        var lines: Int?
        var raw = ""

        init(_ value: String) {
            raw = value
            for field in value.split(separator: " ") {
                let parts = field.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "rows":
                    let bounds = parts[1].split(separator: "-").compactMap { Int($0) }
                    if bounds.count == 2 { (low, high) = (bounds[0], bounds[1]) }
                case "top": atTop = parts[1] == "1"
                case "tail": atTail = parts[1] == "1"
                case "tick": tick = Int(parts[1])
                case "screen": screen = Int(parts[1])
                case "lines": lines = Int(parts[1])
                default: break
                }
            }
        }

        var description: String { raw }
    }

    private func visibleFixtureRows(in app: XCUIApplication) -> VisibleFixtureRows {
        VisibleFixtureRows(liveTerminal(in: app).value as? String ?? "")
    }

    /// Polls the row readout until `condition` holds or `timeout` passes.
    @discardableResult
    private func waitForFixtureRows(
        in app: XCUIApplication,
        timeout: TimeInterval,
        _ condition: (VisibleFixtureRows) -> Bool
    ) -> VisibleFixtureRows {
        let deadline = Date().addingTimeInterval(timeout)
        var rows = visibleFixtureRows(in: app)
        while !condition(rows), Date() < deadline {
            usleep(200_000)
            rows = visibleFixtureRows(in: app)
        }
        return rows
    }

    /// The rows once they have held still for 0.6 s: a drag's momentum has
    /// ended.
    private func settledFixtureRows(in app: XCUIApplication, from rows: VisibleFixtureRows) -> VisibleFixtureRows {
        let deadline = Date().addingTimeInterval(5)
        var current = rows
        var still = 0
        while still < 2, Date() < deadline {
            usleep(300_000)
            let next = visibleFixtureRows(in: app)
            still = next.low == current.low && next.high == current.high ? still + 1 : 0
            current = next
        }
        return current
    }

    /// Whether the heartbeat moves on screen: the painter reaches it.
    private func heartbeatAdvances(in app: XCUIApplication, from rows: VisibleFixtureRows) -> Bool {
        guard let tick = rows.tick else { return false }
        let later = waitForFixtureRows(in: app, timeout: 4) { ($0.tick ?? tick) > tick }
        return (later.tick ?? tick) > tick
    }

    private func mark(_ name: String) {
        lastMarker = name
        print("TESSERA_VISUAL_EVENT \(name) epoch=\(Date().timeIntervalSince1970)")
    }

    /// Window-ordering milestones are screenshotted from their log marker. A
    /// fixed 1.5 s hold let a slow screenshot land after the test had ended
    /// (SpringBoard as strip-after), so the lane acknowledges each one.
    private func holdForWindowOrderCapture(_ label: String) {
        NSLog("TESSERA_WINDOW_ORDER_CAPTURE %@", label)
        lastMarker = label
        holdForExternalCapture()
    }

    private func holdForExternalCapture() {
        // simctl must take three Metal-backed screenshots and select the most
        // complete frame. Keep XCTest (and therefore the app) alive until the
        // slowest of those captures has finished, including the final marker.
        // A lane that acknowledges milestones releases each hold itself, after
        // its captures and any remote stage wait: a fixed hold let slow
        // screenshots, or Vim still starting behind htop, overlap the next
        // gesture. Other lanes keep the three-second hold.
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["TESSERA_VISUAL_CAPTURE_ACK_DIR"], !directory.isEmpty,
              let marker = lastMarker
        else {
            usleep(3_000_000)
            return
        }
        let acknowledgement = URL(fileURLWithPath: directory).appendingPathComponent("\(marker).ack").path
        let abort = URL(fileURLWithPath: directory).appendingPathComponent("abort").path
        let deadline = Date().addingTimeInterval(180)
        while !FileManager.default.fileExists(atPath: acknowledgement) {
            if FileManager.default.fileExists(atPath: abort) {
                XCTFail("the lane stopped before acknowledging \(marker)")
                return
            }
            if Date() > deadline {
                XCTFail("the lane never acknowledged \(marker)")
                return
            }
            usleep(100_000)
        }
    }

    private func requireVisualCaptureRun() throws {
        guard ProcessInfo.processInfo.environment["TESSERA_VISUAL_CAPTURE"] == "1" else {
            throw XCTSkip("visual probes are driven by scripts/integration/run-integration-tests.sh")
        }
    }
}

extension VisualCaptureProbe {
    /// Host-free production chrome; the coordinator captures simctl pixels for
    /// each launch (XCUITest attachments alone do not prove Metal output).
    func testPaneThreadGlyphStatesAndDirectTap() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        for (state, reduced) in [("working", false), ("finished", false), ("needsYou", false),
                                 ("failed", false), ("idle", false), ("working", true)] {
            app.launchEnvironment["TESSERA_AGENT_ATTENTION_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_PANE_THREAD_STATE"] = state
            app.launchEnvironment["TESSERA_PANE_THREAD_REDUCE_MOTION"] = reduced ? "1" : "0"
            app.launch()
            let chip = app.buttons["agent-attention-summary"]
            XCTAssertTrue(chip.waitForExistence(timeout: 12), state)
            XCTAssertGreaterThanOrEqual(chip.frame.width, 44)
            XCTAssertGreaterThanOrEqual(chip.frame.height, 44)
            let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            capture.name = "pane-thread-\(state)-reduced-\(reduced)"; capture.lifetime = .keepAlways
            add(capture)
            chip.tap()
            let result = app.staticTexts["agent-attention-harness-result"]
            let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "review"), object: result)
            XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed)
            app.terminate()
        }
    }

    func testPaneThreadOtherAttentionColoursCountsAndCompactRouting() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        for (state, others, reduced) in [("working", "1", false), ("working", "1", true),
            ("finished", "waiting", false), ("idle", "waiting", false), ("failed", "waiting", false),
            ("working", "finished", false), ("working", "failed", false), ("working", "failed", true),
            ("finished", "failed", false), ("working", "mixed", true),
            ("shell", "waiting", false), ("shell", "failed", false), ("shell", "finished", false)] {
            app.launchEnvironment["TESSERA_AGENT_ATTENTION_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_PANE_THREAD_STATE"] = state
            app.launchEnvironment["TESSERA_PANE_THREAD_OTHERS"] = others
            app.launchEnvironment["TESSERA_PANE_THREAD_REDUCE_MOTION"] = reduced ? "1" : "0"
            app.launch()
            let chip = app.buttons["agent-attention-summary"]
            if phone && state == "shell" {
                XCTAssertFalse(chip.waitForExistence(timeout: 2))
                app.terminate()
                continue
            }
            XCTAssertTrue(chip.waitForExistence(timeout: 12))
            if state != "shell" { XCTAssertTrue(chip.label.localizedCaseInsensitiveContains(state), chip.label) }
            else { XCTAssertFalse(chip.label.localizedCaseInsensitiveContains("idle"), chip.label) }
            XCTAssertEqual(chip.label.contains("waiting"), !phone && ["1", "waiting", "mixed"].contains(others), chip.label)
            if !phone && others == "mixed" { XCTAssertTrue(chip.label.contains("1 waiting, 1 failed, 1 finished"), chip.label) }
            XCTAssertGreaterThanOrEqual(chip.frame.width, 44)
            XCTAssertGreaterThanOrEqual(chip.frame.height, 44)
            let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            capture.name = "pane-thread-\(state)-others-\(others)-reduced-\(reduced)"; capture.lifetime = .keepAlways
            add(capture)
            chip.tap()
            if state == "shell" {
                XCTAssertTrue(app.buttons["agent-attention-open-agent-center"].waitForExistence(timeout: 5))
                app.terminate()
                continue
            }
            if !phone {
                let own = app.buttons["agent-attention-this-pane"]
                XCTAssertTrue(own.waitForExistence(timeout: 5))
                own.tap()
            }
            let result = app.staticTexts["agent-attention-harness-result"]
            let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "review"), object: result)
            XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed)
            app.terminate()
        }
    }

    func testPaneThreadListLeadsWithCurrentPane() throws {
        if UIDevice.current.userInterfaceIdiom == .phone {
            throw XCTSkip("Phone routing is covered by testPaneThreadOtherAttentionColoursCountsAndCompactRouting")
        }
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_ATTENTION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_PANE_THREAD_STATE"] = "working"
        app.launchEnvironment["TESSERA_PANE_THREAD_OTHERS"] = "1"
        app.launch()
        let chip = app.buttons["agent-attention-summary"]
        XCTAssertTrue(chip.waitForExistence(timeout: 12))
        chip.tap()
        let own = app.buttons["agent-attention-this-pane"]
        XCTAssertTrue(own.waitForExistence(timeout: 5))
        let list = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        list.name = "pane-thread-list-leads-with-this-pane"; list.lifetime = .keepAlways
        add(list)
        own.tap()
        let result = app.staticTexts["agent-attention-harness-result"]
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "review"), object: result)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed)
        app.terminate()
    }
}


final class AgentThreadTitleStatusUITests: XCTestCase {
    func testTitleStatusWordsOnTablet() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("tablet title row") }
        try verifyTitleStatus(compact: false)
    }
    func testTitleStatusWordsInCompactMetadata() throws { try verifyTitleStatus(compact: true) }
    func testTitleStatusOnLaptopViewer() throws { try verifyTitleStatus(compact: false, laptop: true) }

    /// (name, environment, expected word). OSC reports go through the real monitor;
    /// fallback cases leave the thread's own state to speak.
    private static let cases: [(String, [String: String], String)] = [
        ("osc-idle", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=idle"], "Ready"),
        ("osc-working-40", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=working:progress=40"], "Working 40%"),
        ("osc-permission-40", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=blocked:kind=permission:progress=40"], "Needs approval"),
        ("osc-question", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=blocked:kind=question"], "Needs an answer"),
        ("osc-auth", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=blocked:kind=auth"], "Sign-in needed"),
        ("osc-blocked", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=blocked"], "Needs input"),
        ("osc-done", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=done"], "Finished"),
        ("osc-error", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=error"], "Failed"),
        ("osc-error-dark", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=error", "TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE": "dark"], "Failed"),
        ("osc-permission-dark", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=blocked:kind=permission", "TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE": "dark"], "Needs approval"),
        ("osc-working-dark", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=working", "TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE": "dark"], "Working"),
        ("historical-falls-back", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=error", "TESSERA_AGENT_THREAD_TITLE_HISTORICAL": "1", "TESSERA_AGENT_THREAD_TITLE_FALLBACK": "working"], "Working"),
        ("setting-off-falls-back", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=error", "TESSERA_AGENT_THREAD_TITLE_ENABLED": "0", "TESSERA_AGENT_THREAD_TITLE_FALLBACK": "finished"], "Finished"),
        ("fallback-waiting", ["TESSERA_AGENT_THREAD_TITLE_FALLBACK": "waitingForInput"], "Needs input"),
        ("fallback-attention", ["TESSERA_AGENT_THREAD_TITLE_FALLBACK": "idle", "TESSERA_AGENT_THREAD_TITLE_ATTENTION": "needsYou"], "Needs input"),
        ("fallback-unavailable", ["TESSERA_AGENT_THREAD_TITLE_FALLBACK": "unavailable"], "Unavailable"),
        ("fallback-idle", ["TESSERA_AGENT_THREAD_TITLE_FALLBACK": "idle"], "Ready"),
        ("osc-permission-ax3", ["TESSERA_AGENT_THREAD_TITLE_OSC": "state=blocked:kind=permission:progress=40", "TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE": "accessibility3"], "Needs approval"),
    ]

    private func verifyTitleStatus(compact: Bool, laptop: Bool = false) throws {
        guard ProcessInfo.processInfo.environment["TESSERA_VISUAL_CAPTURE"] == "1" else {
            throw XCTSkip("Requires the disposable host-free visual capture lane")
        }
        XCUIDevice.shared.orientation = compact || laptop ? .portrait : .landscapeLeft
        let cases = laptop ? Self.cases.filter { ["osc-working-40", "osc-permission-40", "osc-error", "fallback-idle", "osc-permission-ax3"].contains($0.0) } : Self.cases
        for (name, environment, expected) in cases {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = compact ? "compact" : "primary"
            if laptop { app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_LAPTOP"] = "1" }
            for (key, value) in environment { app.launchEnvironment[key] = value }
            app.launch()
            defer { app.terminate() }
            if compact {
                let row = app.buttons["agent-center-v2-thread-claude-thread-visual"]
                XCTAssertTrue(row.waitForExistence(timeout: 8), name)
                row.tap()
            }
            // The laptop row carries the status on its title button; elsewhere one
            // combined element reads "title, status".
            let identifier = laptop ? "agent-center-v2-laptop-title" : "agent-center-v2-title-status"
            let status = app.descendants(matching: .any)[identifier].firstMatch
            XCTAssertTrue(status.waitForExistence(timeout: 8), name)
            XCTAssertTrue(status.label.contains(expected), "\(name): \(status.label)")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "agent-title-\(laptop ? "laptop" : compact ? "compact" : "regular")-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }
}


extension VisualCaptureProbe {
    func testAgentStatusLegendLight() throws { try captureAgentStatusLegend(dark: false, largest: false) }
    func testAgentStatusLegendDark() throws { try captureAgentStatusLegend(dark: true, largest: false) }
    func testAgentStatusLegendLightLargestText() throws { try captureAgentStatusLegend(dark: false, largest: true) }
    func testAgentStatusLegendDarkLargestText() throws { try captureAgentStatusLegend(dark: true, largest: true) }

    /// Run the same four cases on a disposable iPad and iPhone. This extends
    /// the existing host-free Agent Center fixture; it never opens a host.
    private func captureAgentStatusLegend(dark: Bool, largest: Bool) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = phone ? "compact" : "primary"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE"] = dark ? "dark" : "light"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE"] = largest ? "accessibility5" : "standard"
        app.launch()
        let more = app.buttons["agent-center-v2-list-more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(more.frame.width, 44 - 0.01)
        XCTAssertGreaterThanOrEqual(more.frame.height, 44 - 0.01)
        more.tap()
        let help = app.buttons["agent-status-help"].firstMatch
        XCTAssertTrue(help.waitForExistence(timeout: 3))
        help.tap()
        let legend = app.descendants(matching: .any)["agent-status-legend"].firstMatch
        XCTAssertTrue(legend.waitForExistence(timeout: 5))
        let name = "agent-status-legend-\(phone ? "phone" : "pad")-\(dark ? "dark" : "light")-\(largest ? "largest" : "standard")"
        let footer = app.staticTexts["agent-status-legend-footer"]
        // On iPad the legend is a popover. XCTest reports an empty visible
        // frame for the scroll view inside it, so swipe the popover itself;
        // on iPhone it adapts to a sheet and the scroll view works.
        let popover = app.popovers.firstMatch
        let scroller = popover.exists ? popover : legend
        for page in 0..<8 {
            let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            capture.name = "\(name)-\(page)"; capture.lifetime = .keepAlways
            add(capture)
            NSLog("TESSERA_AGENT_STATUS_CAPTURE %@-%d", name, page)
            lastMarker = "\(name)-\(page)"
            holdForExternalCapture()
            if footer.isHittable { break }
            scroller.swipeUp()
        }
        XCTAssertTrue(footer.isHittable, "legend must scroll to the compact-layout explanation")
        app.terminate()
    }
}


extension VisualCaptureProbe {
    func testPhoneSessionBarPortraitMenuAndServingPip() throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone fixture required") }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        defer { app.terminate() }
        for tunnels in ["0", "unconfirmed", "1", "2"] {
            app.launchEnvironment["TESSERA_AGENT_ATTENTION_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_PANE_THREAD_STATE"] = "working"
            app.launchEnvironment["TESSERA_PANE_THREAD_REDUCE_MOTION"] = "1"
            app.launchEnvironment["TESSERA_SESSION_BAR_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_SESSION_BAR_TUNNELS"] = tunnels
            app.launch()
            let tags = ["session-back", "compact-session-switcher", "session-find", "agent-attention-summary", "session-files", "session-more"]
            let targets = tags.map { app.buttons[$0] }
            for target in targets { XCTAssertTrue(target.waitForExistence(timeout: 10), target.identifier) }
            for target in targets { XCTAssertGreaterThanOrEqual(target.frame.width, 44); XCTAssertGreaterThanOrEqual(target.frame.height, 44) }
            for (left, right) in zip(targets, targets.dropFirst()) { XCTAssertLessThanOrEqual(left.frame.maxX, right.frame.minX + 0.5) }
            // Count what is on screen; name every button when the count is off.
            let barButtons = app.otherElements["session-phone-bar"].buttons.allElementsBoundByIndex
            let shown = barButtons.filter { $0.frame.width > 1 && $0.frame.height > 1 }
            let dump = barButtons.map { "\($0.identifier)|\($0.label)|\($0.frame)" }.joined(separator: "; ")
            XCTAssertEqual(shown.filter { !$0.identifier.isEmpty }.count, 6, dump)
            // iOS also lists the more menu as an unlabelled button on that
            // menu's own frame; anything else unnamed is a stray control.
            let moreFrame = app.buttons["session-more"].frame
            for twin in shown where twin.identifier.isEmpty {
                XCTAssertTrue(twin.label.isEmpty && twin.frame == moreFrame, "stray bar control at \(twin.frame); " + dump)
            }
            XCTAssertFalse(app.buttons["tmux-new-window"].exists)
            XCTAssertFalse(app.buttons["session-disconnect"].exists)
            XCTAssertEqual(targets[3].frame.midY, targets[4].frame.midY, accuracy: 0.5)
            let more = targets[5]
            XCTAssertEqual(more.label, "More")
            let serving = tunnels == "1" || tunnels == "2"
            XCTAssertEqual((more.value as? String)?.contains("serving") == true, serving)
            XCTAssertEqual(phoneBarGreenPixels(in: more.frame) > 5, serving, "green pip for \(tunnels)")
            more.tap()
            var rows = ["new"]
            if tunnels != "0" { rows.append("tunnels") }
            rows += ["continue", "disconnect"]
            let menuItems = rows.map { app.buttons["session-more-\($0)"] }
            for item in menuItems { XCTAssertTrue(item.waitForExistence(timeout: 5), item.identifier) }
            XCTAssertFalse(app.buttons["session-more-find"].exists)
            if serving {
                let tunnelRow = app.buttons["session-more-tunnels"]
                let spoken = tunnelRow.label + " " + (tunnelRow.value as? String ?? "")
                XCTAssertTrue(app.staticTexts["\(tunnels) serving"].exists || spoken.contains("\(tunnels) serving"))
            }
            for (top, bottom) in zip(menuItems, menuItems.dropFirst()) { XCTAssertLessThanOrEqual(top.frame.maxY, bottom.frame.minY + 0.5) }
            let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            capture.name = "phone-session-menu-\(tunnels)"; capture.lifetime = .keepAlways; add(capture)
            menuItems.last!.tap()
            let result = app.staticTexts["agent-attention-harness-result"]
            let disconnected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "disconnect"), object: result)
            XCTAssertEqual(XCTWaiter.wait(for: [disconnected], timeout: 5), .completed)
            app.terminate()
        }
    }

    func testPhoneSessionBarLandscapeFitsWithoutMore() throws {
        try requireVisualCaptureRun()
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone fixture required") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_ATTENTION_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_PANE_THREAD_STATE"] = "finished"
        app.launchEnvironment["TESSERA_SESSION_BAR_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SESSION_BAR_TUNNELS"] = "1"
        app.launch()
        defer { app.terminate() }
        let tags = ["session-back", "compact-session-switcher", "tmux-new-window", "session-find", "session-files",
                    "agent-attention-summary", "session-forwarding-button", "session-continuity-menu", "session-disconnect"]
        let targets = tags.map { app.buttons[$0] }
        for target in targets { XCTAssertTrue(target.waitForExistence(timeout: 10), target.identifier) }
        XCTAssertFalse(app.buttons["session-more"].exists)
        for (left, right) in zip(targets, targets.dropFirst()) { XCTAssertLessThanOrEqual(left.frame.maxX, right.frame.minX + 0.5) }
        XCTAssertEqual(targets[4].frame.midY, targets[5].frame.midY, accuracy: 0.5)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "phone-session-landscape-all-controls"; capture.lifetime = .keepAlways; add(capture)
    }

    private func phoneBarGreenPixels(in frame: CGRect) -> Int {
        let screenshot = XCUIScreen.main.screenshot().image
        guard let image = screenshot.cgImage else { return 0 }
        let scale = CGFloat(image.width) / screenshot.size.width
        guard let crop = image.cropping(to: CGRect(x: frame.minX * scale, y: frame.minY * scale,
            width: frame.width * scale, height: frame.height * scale)) else { return 0 }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
        }
        guard drawn else { return 0 }
        return stride(from: 0, to: pixels.count, by: 4).filter { index in
            let red = Int(pixels[index]), green = Int(pixels[index + 1]), blue = Int(pixels[index + 2])
            return green > 120 && green > red * 14 / 10 && green > blue * 11 / 10
        }.count
    }
}

extension VisualCaptureProbe {
    func testAgentThreadBarPhoneCases() throws { try captureThreadBar(compact: true) }
    func testAgentThreadBarIPadCases() throws { try captureThreadBar(compact: false) }

    /// Coordinator runs these on disposable iPhone portrait and iPad landscape.
    /// No fixtures connect to a host or write to a provider terminal.
    private func captureThreadBar(compact: Bool) throws {
        try requireVisualCaptureRun()
        XCUIDevice.shared.orientation = compact ? .portrait : .landscapeLeft
        for count in [0, 1, 2] {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = compact ? "compact" : "primary"
            app.launchEnvironment["TESSERA_AGENT_THREAD_BAR_CHANGES"] = String(count)
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launch()
            defer { app.terminate() }
            let more = app.buttons["agent-center-v2-more"]
            XCTAssertTrue(more.waitForExistence(timeout: 8))
            XCTAssertTrue(app.buttons["agent-center-v2-open-terminal"].exists)
            XCTAssertFalse(app.buttons["agent-center-v2-fork"].exists)
            let changes = app.buttons["agent-center-v2-changes"]
            if count == 0 { XCTAssertFalse(changes.exists) }
            else {
                XCTAssertTrue(changes.waitForExistence(timeout: 5))
                XCTAssertEqual(changes.label, "Changes")
                XCTAssertEqual(changes.value as? String, String(count * 2))
            }
            let actions = app.descendants(matching: .any)["agent-center-v2-thread-actions"].firstMatch
            let actionButtons = actions.buttons.allElementsBoundByIndex
            let dump = "thread actions hold: " + actionButtons.map { "\($0.identifier)|\($0.label)|\($0.frame)" }.joined(separator: ", ")
            let named = actionButtons.filter { !$0.identifier.isEmpty }
            XCTAssertEqual(named.map(\.identifier).sorted(), (["agent-center-v2-open-terminal", "agent-center-v2-more"]
                + (count == 0 ? [] : ["agent-center-v2-changes"])).sorted(), dump)
            // iPadOS also lists each SwiftUI Menu as an unlabelled button on
            // that menu's own frame; anything else unnamed is a stray control.
            let menuFrames = named.filter { $0.identifier == "agent-center-v2-more"
                || (count == 2 && $0.identifier == "agent-center-v2-changes") }.map(\.frame)
            for twin in actionButtons where twin.identifier.isEmpty {
                XCTAssertTrue(twin.label.isEmpty && menuFrames.contains(twin.frame), "stray control at \(twin.frame); " + dump)
            }
            // The glyphs are 44 pt targets, not just their drawing: tap 16 pt
            // below the glyph's centre, inside the square but off the ink.
            func offGlyph(_ element: XCUIElement) -> XCUICoordinate {
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: 16))
            }
            offGlyph(app.buttons["agent-center-v2-open-terminal"]).tap()
            XCTAssertTrue(app.staticTexts["fixture: open terminal"].waitForExistence(timeout: 3), "open terminal missed off its glyph")
            if app.alerts.buttons["OK"].exists { app.alerts.buttons["OK"].tap() }
            let stop = app.buttons["agent-center-v2-interrupt"]
            XCTAssertTrue(stop.exists)
            XCTAssertTrue(app.buttons["agent-center-v2-dictation"].exists)
            func capture(_ state: String) {
                let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                attachment.name = "thread-bar-\(compact ? "phone" : "ipad")-\(count)-\(state)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            capture("stop-empty")
            let composerStopFrame = stop.frame
            more.tap()
            let info = app.buttons["agent-center-v2-info"]
            let fork = app.buttons["agent-center-v2-fork"]
            XCTAssertTrue(info.waitForExistence(timeout: 3))
            XCTAssertTrue(fork.exists)
            XCTAssertLessThan(info.frame.minY, fork.frame.minY)
            // Interrupt stays in the composer; this menu adds no second stop.
            for interrupt in app.buttons.matching(identifier: "agent-center-v2-interrupt").allElementsBoundByIndex {
                XCTAssertEqual(interrupt.frame, composerStopFrame, "interrupt must not also appear in More")
            }
            capture("more")
            info.tap()
            let infoPanel = app.descendants(matching: .any)["agent-center-v2-thread-info"].firstMatch
            let infoClose = app.buttons["agent-center-v2-info-close"]
            XCTAssertTrue(infoClose.waitForExistence(timeout: 3))
            for field in ["codex · gpt-5", "tessera · feat/scroll", "auto mode", "38% ctx", "mac-mini", "codex-thread-visual", "sshTmux · dev · pane %10", "$0.61"] {
                XCTAssertTrue(app.staticTexts[field].exists, "missing info field: \(field)")
            }
            if count > 0 { XCTAssertTrue(app.staticTexts["/fixture/one"].exists) }
            capture("info")
            infoClose.tap()
            let composer = app.textViews["agent-center-v2-composer"]
            XCTAssertTrue(composer.exists)
            composer.tap()
            XCTAssertTrue(stop.isHittable)
            capture("stop-empty-keyboard")
            composer.typeText("queued prompt")
            XCTAssertTrue(stop.isHittable)
            XCTAssertTrue(app.buttons["agent-center-v2-send"].isHittable)
            capture("stop-typed-keyboard")
            stop.tap()
            XCTAssertTrue(app.staticTexts["fixture: interrupted"].waitForExistence(timeout: 3))
            app.terminate()

            // One location opens directly; several retain a separate menu row
            // for each review. A fresh launch avoids the interrupt alert/keyboard.
            if count > 0 {
                app.launch()
                XCTAssertTrue(changes.waitForExistence(timeout: 8))
                // One location is a plain button: prove its whole square opens it.
                if count == 1 { offGlyph(changes).tap() } else { changes.tap() }
                if count == 2 {
                    let first = app.buttons["one · main · ± 2"]
                    let second = app.buttons["two · main · ± 2"]
                    XCTAssertTrue(first.waitForExistence(timeout: 3))
                    XCTAssertTrue(second.exists)
                    capture("locations")
                    second.tap()
                }
                XCTAssertTrue(app.staticTexts["fixture: review /fixture/\(count == 1 ? "one" : "two")"].waitForExistence(timeout: 3))

                // Info's location rows dismiss its popover/sheet before opening
                // the review, including when several worktrees are available.
                app.terminate()
                app.launch()
                XCTAssertTrue(more.waitForExistence(timeout: 8))
                more.tap()
                app.buttons["agent-center-v2-info"].tap()
                XCTAssertTrue(infoClose.waitForExistence(timeout: 3))
                let root = "/fixture/\(count == 1 ? "one" : "two")"
                let location = infoPanel.buttons.containing(.staticText, identifier: root).firstMatch
                XCTAssertTrue(location.waitForExistence(timeout: 5))
                if !location.isHittable { infoPanel.swipeUp() }
                location.tap()
                XCTAssertTrue(app.staticTexts["fixture: review \(root)"].waitForExistence(timeout: 3))
                app.alerts.buttons["OK"].tap()
                XCTAssertTrue(infoPanel.waitForNonExistence(timeout: 3))
                XCTAssertTrue(more.isHittable)
            }
        }
    }
}

extension VisualCaptureProbe {
    /// The person's answers in Codex's and Claude's own question dialogs, as the
    /// card Shared Core derives (AgentAnsweredQuestionsTests covers the parsing).
    /// iPad landscape and iPhone portrait; the attachments are the visual review.
    func testAgentAnsweredQuestionsCard() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "transcript"
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentAnsweredQuestionsFixture()
        app.launch()
        defer { app.terminate() }
        let card = app.descendants(matching: .any)["agent-answered-questions"].firstMatch
        if !card.waitForExistence(timeout: 8) {
            let row = app.buttons["agent-center-v2-thread-answered-card"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), "the fixture thread must be listed")
            row.tap()
        }
        XCTAssertTrue(card.waitForExistence(timeout: 15), "the answers must render as their card")
        for text in ["Which tests should run before the release?", "Unit and integration",
                     "Use the disposable fixture, not my Mac.", "Indigo (Recommended)", "every word of it."] {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists, text)
        }
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "send_user_message_question_reply")).firstMatch.exists)
        // A person's message: on the trailing side of the transcript.
        let transcript = app.scrollViews["agent-center-v2-transcript"].firstMatch
        if transcript.exists { XCTAssertGreaterThan(card.frame.midX, transcript.frame.midX) }
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "layout settles")], timeout: 1)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "agent-answered-questions-\(phone ? "iphone" : "ipad")"; capture.lifetime = .keepAlways
        add(capture)
    }

    /// Peer v35 (iPad): the card that arrived while its thread was on screen
    /// cut a choice's long note to one line. The same thread, live.
    func testAgentAnsweredQuestionsCardArrivesLive() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let note = "Use the Indigo accent for this one disposable review. Keep the note with that choice, including marker codex-v35-choice-note-end."
        let answers: [[String: Any]] = [
            ["header": "Accent", "question": "Which accent should Codex QA use?", "answer": "Indigo", "note": note],
            ["header": "Location", "question": "Where should Codex QA run?",
             "answer": "Use only the disposable Codex workspace. Keep this complete typed response so it wraps on compact screens, including the final marker codex-v35-custom-answer-end."],
        ]
        let asked: [[String: Any]] = [
            ["recordID": "ask", "role": "user", "blocks": [["text": ["_0": "Use request_user_input exactly once to ask me exactly two multiple-choice questions now. After I answer, reply only codex-v35-answered."]]]],
            ["recordID": "call", "role": "assistant", "blocks": [["toolCall": ["name": "request_user_input", "preview": "{\"questions\":[]}", "callID": "call_q"]]]],
        ]
        let answered = asked + [
            ["recordID": "answered", "role": "user", "blocks": [["answeredQuestions": ["_0": answers]]]],
            ["recordID": "reply", "role": "assistant", "blocks": [["text": ["_0": "codex-v35-answered"]]]],
        ]
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "transcript"
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentTranscriptFixture(messages: asked, status: "working")
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_LATER_B64"] = try agentTranscriptFixture(messages: answered, status: "idle")
        // A phone opens the thread from its list first; the card must arrive after that.
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_LATER_SECONDS"] = phone ? "15" : "2"
        app.launch()
        defer { app.terminate() }
        let card = app.descendants(matching: .any)["agent-answered-questions"].firstMatch
        if phone {
            let row = app.buttons["agent-center-v2-thread-answered-live"]
            XCTAssertTrue(row.waitForExistence(timeout: 5), "the fixture thread must be listed")
            row.tap()
            let toolRun = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "request_user_input")).firstMatch
            XCTAssertTrue(toolRun.waitForExistence(timeout: 5), "the thread opens before its card arrives")
            XCTAssertFalse(card.exists, "the card arrives while the thread is on screen")
        }
        XCTAssertTrue(card.waitForExistence(timeout: 30), "the answers must arrive as their card")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "layout settles")], timeout: 1.5)
        let noteText = app.staticTexts.matching(NSPredicate(format: "label == %@", note)).firstMatch
        let answer = app.staticTexts.matching(NSPredicate(format: "label == %@", "Indigo")).firstMatch
        XCTAssertTrue(noteText.exists, "the note is its own text")
        XCTAssertTrue(answer.exists, "the choice is its own text")
        // A wrapped note is taller than the one-line answer above it.
        XCTAssertGreaterThan(noteText.frame.height, answer.frame.height * 1.5, "the note must wrap, not be cut to one line")
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "agent-answered-questions-live-\(phone ? "iphone" : "ipad")"; capture.lifetime = .keepAlways
        add(capture)
    }

    /// Diagnostic: how transcript prose selects and clears (device report
    /// 2026-11-29: a double tap or double click selects a word only
    /// sometimes, and a tap elsewhere never clears the selection).
    func testProbeTranscriptSelection() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = true
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        for variant in ["base", "both", "range"] { try probeTranscriptSelection(variant: variant, phone: phone) }
    }

    /// Diagnostic: whether a long press selects in a list item, fresh and after a clear.
    func testProbeTranscriptLongPress() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = true
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        for variant in ["base", "both"] { try probeTranscriptSelection(variant: variant, phone: phone, script: "press") }
    }

    /// Diagnostic: which list items a long press selects (the first item of a
    /// list ignored long press and double tap on iPadOS 27.2, fix or not).
    func testProbeTranscriptListItems() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = true
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        try probeTranscriptSelection(variant: "both", phone: phone, script: "lists")
    }

    /// Diagnostic: can a drag select across texts of one reply? Variant
    /// "legacy" draws each paragraph and list item as its own SwiftUI text.
    func testProbeTranscriptSelectionSpan() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = true
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let variants = ProcessInfo.processInfo.environment["TESSERA_PROBE_VARIANTS"].map { $0.split(separator: ",").map(String.init) } ?? ["both"]
        let scripts = ProcessInfo.processInfo.environment["TESSERA_PROBE_SCRIPT"].map { $0.split(separator: ",").map(String.init) } ?? ["span"]
        for script in scripts {
            // The layout comparison always shows both layouts.
            for variant in script == "rich" ? ["legacy", "both"] : variants {
                try probeTranscriptSelection(variant: variant, phone: phone, script: script)
            }
        }
    }

    /// A press within about 15 pt above the next selectable text selected
    /// nothing (iPadOS 27.2) until each prose `Text` got its frame as its
    /// interaction shape. Variant "noshape" shows the failure.
    func testProbeTranscriptSelectionZones() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = true
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let variants = ProcessInfo.processInfo.environment["TESSERA_PROBE_VARIANTS"].map { $0.split(separator: ",").map(String.init) } ?? ["both"]
        for variant in variants { try probeTranscriptSelection(variant: variant, phone: phone, script: "zones") }
    }

    /// Where each paragraph and list item sits, measured once per script in
    /// the per-text SwiftUI layout. A native prose run is one text area to
    /// accessibility, so its probes press at these places; its layout keeps
    /// the same spacing (within 2 pt over a reply, iPadOS 27.2).
    private static var measuredSelectionFrames: [String: [String: CGRect]] = [:]

    /// A transcript line to press, by its frame.
    private struct ProbeRow: Equatable {
        let frame: CGRect
        let origin: XCUICoordinate
        func coordinate(withNormalizedOffset offset: CGVector) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: frame.minX + offset.dx * frame.width, dy: frame.minY + offset.dy * frame.height))
        }
        static func == (a: Self, b: Self) -> Bool { a.frame == b.frame }
    }

    private func probeTranscriptSelection(variant: String, phone: Bool, script: String = "edit", measureOnly: Bool = false) throws {
        if !measureOnly, variant != "legacy", Self.measuredSelectionFrames[script] == nil {
            try probeTranscriptSelection(variant: "legacy", phone: phone, script: script, measureOnly: true)
        }
        let reply = (["lists", "zones", "span"].contains(script) ? [
            "Alpha paragraph holds several plain words to select.",
            "- Charlie item carries words\n- Delta item carries words\n- Golf item carries words",
            "Echo paragraph sits between the two lists.",
            "1. Hotel item carries words\n2. India item carries words",
            "Juliet paragraph closes the reply with words.",
        ] : [
            "Alpha paragraph holds several plain words to select.",
            "Bravo paragraph keeps more plain words below it.",
            "- Charlie item carries words\n- Delta item carries words",
            "Foxtrot points to [the guide](https://example.com/guide) among words.",
            "Echo paragraph closes the reply with words.",
        ]).joined(separator: "\n\n")
        var replyBlocks: [[String: Any]] = [["text": ["_0": reply]]]
        if script == "mix" {
            // Selectable SwiftUI text (code, a shell command) between native runs.
            replyBlocks = [
                ["text": ["_0": [
                    "Alpha paragraph holds several plain words to select.",
                    "- Charlie item carries words\n- Delta item carries words\n- Golf item carries words",
                    "```\nlet code = 1\n```",
                    "Echo paragraph sits between the two lists.",
                ].joined(separator: "\n\n")]],
                ["shellCommand": ["command": "ls -la", "output": "total 0", "exitCode": 0, "outputTruncated": false]],
                ["text": ["_0": "Juliet paragraph closes the reply with words."]],
            ]
        }
        var ask = "Summarize the release."
        if script == "rich" {
            // Layout parity: every prose form beside code, a table and a quote.
            ask = "Summarize the release.\n\nKeep it short and list the changes."
            replyBlocks = [["text": ["_0": [
                "Alpha paragraph with **bold**, *italic*, `inline code` and [a link](https://example.com/guide).",
                "## Changes",
                "- First item that is long enough to wrap onto a second line on a phone so the hanging indent shows\n- Second item\n  - Nested item one\n  - Nested item two\n- [x] Done task\n- [ ] Open task",
                "1. Ordered one\n2. Ordered two",
                "> Quoted paragraph with words.",
                "```swift\nlet code = 1\n```",
                "| Name | Value |\n| --- | --- |\n| alpha | 1 |",
                "### Notes",
                "Final paragraph closes the reply with a line\\\nbreak inside it.",
            ].joined(separator: "\n\n")]]]
        }
        let messages: [[String: Any]] = [
            ["recordID": "ask", "role": "user", "blocks": [["text": ["_0": ask]]]],
            ["recordID": "reply", "role": "assistant", "blocks": replyBlocks],
        ]
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "transcript"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_APPEARANCE"] = "dark"
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentTranscriptFixture(messages: messages, status: "idle")
        // bare: neither fix; noshape: observers only; noclear: shape only.
        app.launchEnvironment["TESSERA_TRANSCRIPT_SELECTION_CLEAR"] =
            ["base": "0", "both": "1", "noshape": "1", "bare": "absent", "noclear": "absent", "legacy": "1"][variant] ?? variant
        if ["noshape", "bare"].contains(variant) { app.launchEnvironment["TESSERA_TRANSCRIPT_TEXT_SHAPE"] = "off" }
        // legacy: one selectable SwiftUI text per paragraph and list item.
        if variant == "legacy" { app.launchEnvironment["TESSERA_TRANSCRIPT_PROSE"] = "swiftui" }
        app.launch()
        defer { app.terminate() }
        if phone {
            let row = app.buttons["agent-center-v2-thread-answered-live"]
            if row.waitForExistence(timeout: 10) { row.tap() }
        }
        func element(_ prefix: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)).firstMatch
        }
        XCTAssertTrue(element("Alpha paragraph").waitForExistence(timeout: 30), "the reply renders")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: 2)
        let prefixes = ["alpha": "Alpha paragraph", "bravo": "Bravo paragraph", "charlie": "Charlie item", "delta": "Delta item",
                        "echo": "Echo paragraph", "foxtrot": "Foxtrot points", "golf": "Golf item", "hotel": "Hotel item",
                        "india": "India item", "juliet": "Juliet paragraph"]
        if variant == "legacy" {
            var frames: [String: CGRect] = [:]
            for (name, prefix) in prefixes {
                let match = element(prefix)
                if match.exists { frames[name] = match.frame }
            }
            Self.measuredSelectionFrames[script] = frames
            if measureOnly { return }
        }
        let frames = Self.measuredSelectionFrames[script] ?? [:]
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func text(_ prefix: String) -> ProbeRow {
            let name = prefixes.first { $0.value == prefix }?.key ?? prefix
            return ProbeRow(frame: frames[name] ?? .zero, origin: origin)
        }
        let alpha = text("Alpha paragraph"), bravo = text("Bravo paragraph"), charlie = text("Charlie item")
        let echo = text("Echo paragraph"), foxtrot = text("Foxtrot points"), delta = text("Delta item")
        let rows = frames.mapValues { ProbeRow(frame: $0, origin: origin) }
        for (name, row) in rows.sorted(by: { $0.key < $1.key }) {
            NSLog("PROBE frame %@ %@", name, NSCoder.string(for: row.frame))
        }
        var step = 0
        @discardableResult
        func snap(_ name: String) -> Bool {
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: 0.8)
            let shot = XCUIScreen.main.screenshot()
            let counts = rows.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\(Self.highlightPixels(shot, in: $0.value.frame))" }
            let menu = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch.exists
            NSLog("PROBE %@ step %02d %@ menu=%@ highlight %@", variant, step, name, menu ? "yes" : "no", counts.joined(separator: " "))
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = String(format: "sel-%@-%02d-%@", variant, step, name); attachment.lifetime = .keepAlways
            add(attachment)
            step += 1
            return menu
        }
        func at(_ element: ProbeRow, _ dx: CGFloat) -> XCUICoordinate {
            element.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.5))
        }
        /// Where a touch drag ends to select through `element`: iOS keeps the
        /// selection's end about a line above the finger, so it stays visible.
        func through(_ element: ProbeRow, _ dx: CGFloat) -> XCUICoordinate {
            at(element, dx).withOffset(CGVector(dx: 0, dy: 26))
        }
        // Rows top to bottom: alpha, bravo, charlie, delta, foxtrot, echo. A
        // selection's menu sits above it, so each step targets a row below
        // the current selection or far from it.
        let blank = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.windows.firstMatch.frame.maxX - 40, dy: charlie.frame.midY))
        if script == "rich" {
            snap("initial")
            return
        }
        if script == "mix" {
            let golf = text("Golf item"), juliet = text("Juliet paragraph")
            snap("initial")
            at(charlie, 0.15).press(forDuration: 1.0, thenDragTo: through(golf, 0.9))
            snap("press-drag-charlie-to-golf")
            blank.tap()
            snap("clear")
            at(alpha, 0.1).press(forDuration: 1.0, thenDragTo: through(golf, 0.9))
            snap("press-drag-alpha-to-golf")
            blank.tap()
            snap("clear")
            for (name, row) in [("press-echo-after-code", echo), ("press-juliet-after-shell", juliet)] {
                at(row, 0.15).press(forDuration: 1.0)
                let selected = snap(name)
                if variant == "both" { XCTAssertTrue(selected, "\(name) selects") }
                blank.tap()
                snap("clear")
            }
            delta.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).doubleTap()
            snap("doubletap-delta")
            blank.tap()
            snap("clear")
            return
        }
        if script == "span" {
            // Drag-select across texts (device report 2026-11-29: a drag
            // can't cross from one list item into the next).
            let golf = text("Golf item"), juliet = text("Juliet paragraph")
            snap("initial")
            let drags: [(String, ProbeRow, CGFloat, ProbeRow, CGFloat)] = [
                ("press-drag-within-alpha", alpha, 0.05, alpha, 0.95),
                ("press-drag-charlie-to-golf", charlie, 0.15, golf, 0.9),
                ("press-drag-echo-to-juliet", echo, 0.1, juliet, 0.9),
            ]
            for (name, from, fx, to, tx) in drags {
                at(from, fx).press(forDuration: 1.0, thenDragTo: to == from ? at(to, tx) : through(to, tx))
                snap(name)
                blank.tap()
                snap("clear")
            }
            // Select a word, then drag its end handle into a later text.
            for (name, from, to) in [("handle-alpha-within", alpha, alpha), ("handle-charlie-to-golf", charlie, golf),
                                     ("handle-echo-to-juliet", echo, juliet)] {
                at(from, 0.15).press(forDuration: 1.0)
                snap(name + "-word")
                let shot = XCUIScreen.main.screenshot()
                guard let end = Self.highlightMaxX(shot, in: from.frame) else { snap(name + "-nohandle"); continue }
                let handle = origin.withOffset(CGVector(dx: end, dy: from.frame.maxY + 3))
                let target = to == from ? at(to, 0.95) : at(to, 0.9)
                handle.press(forDuration: 0.3, thenDragTo: target)
                snap(name)
                blank.tap()
                snap("clear")
            }
            return
        }
        if script == "zones" {
            let golf = text("Golf item"), juliet = text("Juliet paragraph")
            snap("initial")
            // Names say what each press did without the hit shape ("noshape"):
            // fail = within ~15 pt above the next text. With it, every press selects.
            let presses: [(String, ProbeRow, CGFloat, Bool)] = [
                ("alpha-top-pass", alpha, 0.2, false), ("alpha-bottom-fail", alpha, 0.9, false),
                ("golf-top-pass", golf, 0.1, false), ("golf-bottom-fail", golf, 0.9, false),
                ("juliet-bottom-pass", juliet, 0.9, false), ("delta-top-pass", delta, 0.05, false),
                ("delta-mid-fail-doubletap", delta, 0.5, true), ("delta-top-pass-doubletap", delta, 0.05, true),
                ("golf-mid-pass-doubletap", golf, 0.5, true), ("golf-bottom-fail-doubletap", golf, 0.9, true),
            ]
            // TESSERA_PROBE_PRESSES limits the run to the named presses.
            let only = ProcessInfo.processInfo.environment["TESSERA_PROBE_PRESSES"].map { Set($0.split(separator: ",").map(String.init)) }
            // iOS 26 SwiftUI Text has no word selection: a long press offers
            // Copy and Share for the whole text and a double tap does nothing.
            let wordSelection = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
            for (name, row, dy, double) in presses where only?.contains(name) ?? true {
                // Near the leading edge: a wrapped paragraph's last line (iPhone) is short.
                let point = row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: dy))
                if double { point.doubleTap() } else { point.press(forDuration: 1.0) }
                let selected = snap("press-" + name)
                if variant == "both", wordSelection || !double { XCTAssertTrue(selected, "\(name) selects the word under the press") }
                blank.tap()
                snap("clear")
            }
            return
        }
        if script == "lists" {
            let golf = text("Golf item"), hotel = text("Hotel item"), india = text("India item"), juliet = text("Juliet paragraph")
            snap("initial")
            let presses: [(String, ProbeRow, CGFloat, CGFloat)] = [
                ("charlie-60", charlie, 0.6, 0.5), ("delta-60", delta, 0.6, 0.5), ("golf-60", golf, 0.6, 0.5),
                ("hotel-60", hotel, 0.6, 0.5), ("india-60", india, 0.6, 0.5), ("juliet-60", juliet, 0.6, 0.5),
                ("charlie-15", charlie, 0.15, 0.5), ("charlie-90", charlie, 0.9, 0.5),
                ("charlie-top", charlie, 0.6, 0.15), ("charlie-bottom", charlie, 0.6, 0.85),
                ("hotel-15", hotel, 0.15, 0.5), ("charlie-again", charlie, 0.6, 0.5),
            ]
            for (name, row, dx, dy) in presses {
                row.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)).press(forDuration: 1.0)
                snap("press-" + name)
                blank.tap()
                snap("clear")
            }
            return
        }
        snap("initial")
        if script == "press" {
            at(charlie, 0.6).press(forDuration: 1.0)
            snap("press-charlie-fresh")
            blank.tap()
            snap("tap-blank")
            at(echo, 0.6).press(forDuration: 1.0)
            snap("press-echo-after-clear")
            blank.tap()
            snap("tap-blank")
            at(delta, 0.6).press(forDuration: 1.0)
            snap("press-delta-after-clear")
            blank.tap()
            snap("tap-blank")
            at(charlie, 0.5).doubleTap()
            snap("doubletap-charlie")
            blank.tap()
            snap("tap-blank")
            at(alpha, 0.48).press(forDuration: 1.0)
            snap("press-alpha-after-clear")
            return
        }
        at(alpha, 0.48).press(forDuration: 1.0)
        snap("press-alpha-several")
        at(bravo, 0.5).doubleTap()
        snap("doubletap-bravo-over-alpha")
        at(echo, 0.6).doubleTap()
        snap("doubletap-echo-over-bravo")
        at(echo, 0.3).doubleTap()
        snap("doubletap-echo-other-word")
        blank.tap()
        snap("tap-blank")
        at(bravo, 0.08).press(forDuration: 0.8, thenDragTo: at(bravo, 0.85))
        snap("drag-bravo-clean")
        at(echo, 0.08).press(forDuration: 0.8, thenDragTo: at(echo, 0.85))
        snap("drag-echo-over-bravo")
        at(alpha, 0.08).press(forDuration: 0.8, thenDragTo: at(alpha, 0.85))
        snap("drag-alpha-over-echo")
        at(echo, 0.5).tap()
        snap("tap-echo")
        at(charlie, 0.6).press(forDuration: 1.0)
        snap("press-charlie")
        at(echo, 0.5).tap()
        snap("tap-echo-clears-charlie")
    }

    /// Pixels in `frame` tinted like a text selection (blue over the dark
    /// transcript), for the selection probe.
    /// The rightmost highlighted column inside `frame`, in points: the end of
    /// a one-line selection, where its end handle sits.
    private static func highlightMaxX(_ shot: XCUIScreenshot, in frame: CGRect) -> CGFloat? {
        let image = shot.image
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = image.size
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(at: .zero) }
        guard let cg = rendered.cgImage, frame.width > 0, frame.height > 0 else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let sx = CGFloat(width) / size.width, sy = CGFloat(height) / size.height
        let top = max(0, Int((frame.minY + 2) * sy)), bottom = min(height, Int((frame.maxY - 2) * sy))
        let left = max(0, Int(frame.minX * sx)), right = min(width, Int(frame.maxX * sx))
        guard top < bottom, left < right else { return nil }
        var maxX: Int?
        for y in top..<bottom {
            for x in left..<right {
                let i = (y * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                if b > 60, b >= r + 40, b >= g + 20, x > (maxX ?? -1) { maxX = x }
            }
        }
        return maxX.map { CGFloat($0) / sx }
    }

    private static func highlightPixels(_ shot: XCUIScreenshot, in frame: CGRect) -> Int {
        let image = shot.image
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = image.size
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(at: .zero) }
        guard let cg = rendered.cgImage, frame.width > 0, frame.height > 0 else { return -1 }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return -1 }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let sx = CGFloat(width) / size.width, sy = CGFloat(height) / size.height
        let rect = frame.insetBy(dx: -4, dy: -4)
        let top = max(0, Int(rect.minY * sy)), bottom = min(height, Int(rect.maxY * sy))
        let left = max(0, Int(rect.minX * sx)), right = min(width, Int(rect.maxX * sx))
        // A row scrolled off the screenshot counts nothing rather than trapping.
        guard top < bottom, left < right else { return 0 }
        var count = 0
        for y in top..<bottom {
            for x in left..<right {
                let i = (y * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                if b > 60, b >= r + 40, b >= g + 20 { count += 1 }
            }
        }
        return count
    }

    /// Consecutive tool calls read as one collapsed row (device report
    /// 2026-11-24: three Bash calls drew three rows, each with its glyph, as
    /// they had not since 0.4.1). Expanding the row shows every call.
    func testAgentConsecutiveToolCallsCollapseIntoOneRow() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let fixture = try launchToolRunFixture()
        let app = fixture.app, run = fixture.run, callRows = fixture.callRows
        defer { app.terminate() }
        XCTAssertTrue(run.label.contains("3 tool calls"), "the row summarizes the run: \(run.label)")
        XCTAssertEqual(run.value as? String, "Collapsed")
        fixture.shot("collapsed")
        // Collapsed, no call shows as its own row (a shell call reads "Bash";
        // its command stays behind the call's own disclosure).
        // The run's own label names its latest call ("3 tool calls · Bash");
        // XCUITest lists that text too, so count only rows outside the run.
        // A disclosure row lists as a button and its text a point or two
        // apart; rows sit 20 pt or more apart. Count rows by gaps between
        // midpoints, not fixed bands, so one row never straddles two.
        func rowsOutsideRun() -> Int {
            let frame = run.frame
            let mids = callRows.allElementsBoundByIndex
                .filter { !frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                .map(\.frame.midY).sorted()
            return mids.isEmpty ? 0 : 1 + zip(mids, mids.dropFirst()).filter { $1 - $0 > 12 }.count
        }
        XCTAssertEqual(rowsOutsideRun(), 0, "every call stays inside the collapsed row")
        // The count and the latest call share a line at default sizes.
        let (count, latest) = try fixture.countAndLatest()
        XCTAssertLessThan(abs(latest.midY - count.midY), 4, "the latest call follows the count on its line: \(count) / \(latest)")
        run.tap()
        XCTAssertTrue(NSPredicate(format: "value == %@", "Expanded").evaluate(with: run) || {
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Expanded"), object: run)], timeout: 3)
            return (run.value as? String) == "Expanded"
        }(), "the row expands")
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rowsOutsideRun() >= 3 }, object: nil)],
                           timeout: 5)
        XCTAssertEqual(rowsOutsideRun(), 3, "expanded, each call has its row")
        fixture.shot("expanded")
    }

    /// At accessibility sizes the latest call goes under the count rather
    /// than being squeezed beside it (review r11, finding 1).
    func testAgentToolRunStacksItsLatestCallAtAccessibilitySizes() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let fixture = try launchToolRunFixture(dynamicType: "accessibility3")
        defer { fixture.app.terminate() }
        // Larger rows can push the run above the fold: scroll back to it.
        for _ in 0..<4 where !fixture.run.isHittable { fixture.marker.swipeDown(velocity: .slow) }
        XCTAssertTrue(fixture.run.isHittable, "the run is on screen")
        let (count, latest) = try fixture.countAndLatest()
        fixture.shot("collapsed-ax3")
        XCTAssertGreaterThan(count.height, 20, "the harness applied an accessibility size: \(count)")
        XCTAssertGreaterThanOrEqual(latest.minY, count.maxY - 1, "the latest call sits under the count: \(count) / \(latest)")
        XCTAssertLessThanOrEqual(latest.height, count.height * 1.5, "the latest call keeps to one line: \(latest)")
    }

    private struct ToolRunFixture {
        let app: XCUIApplication
        let run: XCUIElement
        let marker: XCUIElement
        let callRows: XCUIElementQuery
        let shot: (String) -> Void

        /// Frames of the run's count and of its latest call, as XCUITest
        /// lists the texts inside the run's button.
        func countAndLatest() throws -> (CGRect, CGRect) {
            let frame = run.frame
            let inRun = { (e: XCUIElement) in frame.contains(CGPoint(x: e.frame.midX, y: e.frame.midY)) }
            let count = try XCTUnwrap(app.staticTexts.matching(NSPredicate(format: "label == %@", "3 tool calls"))
                .allElementsBoundByIndex.first(where: inRun), "the count is a text inside the run")
            let latest = try XCTUnwrap(callRows.allElementsBoundByIndex.first(where: inRun), "the latest call is a text inside the run")
            return (count.frame, latest.frame)
        }
    }

    /// Three consecutive Bash calls with results, then an answer, in the
    /// Agent Center harness transcript.
    private func launchToolRunFixture(dynamicType: String = "standard") throws -> ToolRunFixture {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        let style = UITraitCollection.current.userInterfaceStyle == .dark ? "dark" : "light"
        var messages: [[String: Any]] = [["recordID": "u1", "role": "user",
                                          "blocks": [["text": ["_0": "Check the build and the tests."]]]]]
        for (i, command) in ["git status --short", "swift build", "swift test --filter Grouping"].enumerated() {
            messages.append(["recordID": "c\(i)", "role": "assistant", "blocks": [["toolCall": [
                "name": "Bash", "preview": "{\"command\":\"\(command)\"}", "callID": "call_\(i)"]]]])
            messages.append(["recordID": "r\(i)", "role": "user", "blocks": [["toolResult": [
                "preview": "ok \(i)", "truncated": false, "callID": "call_\(i)"]]]])
        }
        messages.append(["recordID": "a1", "role": "assistant", "blocks": [["text": ["_0": "grouping-marker: all three passed."]]]])
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "transcript"
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentTranscriptFixture(messages: messages, status: "idle")
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_DYNAMIC_TYPE"] = dynamicType
        app.launch()
        let marker = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "grouping-marker")).firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 15), "the transcript loaded")
        let runs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-tool-run-"))
        XCTAssertEqual(runs.count, 1, "three consecutive calls and their results form one row")
        let suffix = "\(style)-\(pad ? "ipad" : "iphone")"
        return ToolRunFixture(
            app: app, run: runs.firstMatch, marker: marker,
            callRows: app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Bash")),
            shot: { [weak self] name in
                let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                attachment.name = "agent-tool-run-\(name)-\(suffix)"; attachment.lifetime = .keepAlways
                self?.add(attachment)
            })
    }

    /// Rows scrolled under the iPad thread header must not show through the
    /// title and status (peer r10d). The header band with a long transcript
    /// behind it matches the band with nothing behind it.
    func testAgentThreadHeaderHidesRowsBehindIt() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("the compact navigation bar draws its own edge") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let style = UITraitCollection.current.userInterfaceStyle == .dark ? "dark" : "light"
        func ask(_ i: Int) -> [[String: Any]] {
            [["recordID": "u\(i)", "role": "user", "blocks": [["text": ["_0": "Timed QA prompt \(i). Run exactly one read-only shell command: sleep 75, then reply only marker-\(i)."]]]],
             ["recordID": "t\(i)", "role": "assistant", "blocks": [["toolCall": ["name": "request_user_input", "preview": "{\"questions\":[]}", "callID": "call_\(i)"]]]],
             ["recordID": "a\(i)", "role": "assistant", "blocks": [["text": ["_0": "marker-\(i)"]]]]]
        }
        func header(_ messages: [[String: Any]], _ name: String) throws -> CGImage {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
            app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "transcript"
            app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentTranscriptFixture(messages: messages, status: "idle")
            app.launch()
            defer { app.terminate() }
            let chrome = app.descendants(matching: .any)["agent-center-v2-thread-chrome"].firstMatch
            XCTAssertTrue(chrome.waitForExistence(timeout: 10), "the thread header")
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "marker-")).firstMatch.waitForExistence(timeout: 10))
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "launch settles")], timeout: 4)
            let shot = XCUIScreen.main.screenshot()
            let screen = XCTAttachment(screenshot: shot)
            screen.name = "agent-thread-header-\(name)-\(style)-ipad"; screen.lifetime = .keepAlways
            add(screen)
            // A landscape capture arrives as the portrait framebuffer, the UI a
            // quarter turn clockwise (element screenshots crop the wrong place).
            let image = try XCTUnwrap(shot.image.cgImage, "the screen's pixels")
            let window = app.windows.firstMatch.frame
            var rect = chrome.frame
            if (window.width > window.height) != (image.width > image.height) {
                rect = CGRect(x: window.height - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
            }
            let scale = CGFloat(max(image.width, image.height)) / max(window.width, window.height)
            let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
                .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let band = try XCTUnwrap(image.cropping(to: pixels), "the header's pixels")
            let crop = XCTAttachment(image: UIImage(cgImage: band))
            crop.name = "agent-thread-header-band-\(name)-\(style)-ipad"; crop.lifetime = .keepAlways
            add(crop)
            return band
        }
        let clear = try header(ask(0), "clear")
        let covered = try header((0..<14).flatMap(ask), "covered")
        XCTAssertEqual(clear.width, covered.width); XCTAssertEqual(clear.height, covered.height)
        let changed = try XCTUnwrap(Self.changedPixelFraction(clear, covered, threshold: 24))
        // A mean difference hid a light-mode leak: a row's text behind the
        // title changed 1.2% of the band's pixels by more than 24/255 while
        // the mean stayed at 0.002. A clean band changes none.
        XCTAssertLessThan(changed, 0.001, "rows behind the header show through it (\(style), \(changed) of its pixels changed)")
    }

    /// The iPad session bar's labels and glyphs must be as sharp over Liquid
    /// Glass as over solid chrome (device report 2026-11-24: the whole bar
    /// read as frosted, only the warning glyph crisp). A bar-wide glass
    /// container had drawn the groups' glass above their labels.
    /// Calibrated on a disposable iPad, dark: fixed 0.84 of solid, broken 0.05.
    func testIPadSessionBarLabelsStayCrispOverLiquidGlass() throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("the compact bar keeps its surface outside the container") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let style = UITraitCollection.current.userInterfaceStyle == .dark ? "dark" : "light"
        func switcher(_ material: String) throws -> CGImage {
            let app = XCUIApplication()
            app.launchEnvironment["TESSERA_TMUX_WINDOW_CLOSE_HARNESS"] = "1"
            // Refutation hook: the DEBUG switch restores the old container.
            if let old = ProcessInfo.processInfo.environment["TESSERA_DEBUG_IPAD_BAR_GLASS_CONTAINER"] {
                app.launchEnvironment["TESSERA_DEBUG_IPAD_BAR_GLASS_CONTAINER"] = old
            }
            app.launchArguments += ["-tessera.pref.chromeMaterial", material]
            app.launch()
            defer { app.terminate() }
            let element = app.buttons["session-tmux-switcher"].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 15), "the session switcher in the bar")
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "glass settles")], timeout: 3)
            let shot = XCUIScreen.main.screenshot()
            let screen = XCTAttachment(screenshot: shot)
            screen.name = "ipad-session-bar-\(material)-\(style)"; screen.lifetime = .keepAlways
            add(screen)
            let image = try XCTUnwrap(shot.image.cgImage, "the screen's pixels")
            let window = app.windows.firstMatch.frame
            var rect = element.frame
            if (window.width > window.height) != (image.width > image.height) {
                rect = CGRect(x: window.height - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
            }
            let scale = CGFloat(max(image.width, image.height)) / max(window.width, window.height)
            let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
                .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let crop = try XCTUnwrap(image.cropping(to: pixels), "the switcher's pixels")
            let attachment = XCTAttachment(image: UIImage(cgImage: crop))
            attachment.name = "ipad-session-bar-switcher-\(material)-\(style)"; attachment.lifetime = .keepAlways
            add(attachment)
            return crop
        }
        let solidCrop = try switcher("solid"), glassCrop = try switcher("liquidGlass")
        let solid = try XCTUnwrap(Self.edgeEnergy(solidCrop), "solid sharpness")
        let glass = try XCTUnwrap(Self.edgeEnergy(glassCrop), "glass sharpness")
        // A run where both launches resolved to the same surface (an OS or
        // Reduce Transparency fallback) would pass at a ratio near 1 without
        // testing glass: the two surfaces must actually differ.
        // The same switcher in the same place gives same-size crops; a size
        // change means the bar laid out differently and the comparison is void.
        XCTAssertEqual(solidCrop.width, glassCrop.width, "the switcher kept its width across materials (\(style))")
        XCTAssertEqual(solidCrop.height, glassCrop.height, "the switcher kept its height across materials (\(style))")
        let changed = try XCTUnwrap(Self.changedPixelFraction(solidCrop, glassCrop, threshold: 12), "surface difference")
        XCTAssertGreaterThan(changed, 0.05, "Liquid Glass rendered like Solid (\(style)); the test did not exercise glass")
        NSLog("ipad-bar-sharpness style=%@ solid=%.3f glass=%.3f ratio=%.3f", style, solid, glass, glass / solid)
        XCTAssertGreaterThan(solid, 1, "the solid bar drew its label (\(style))")
        XCTAssertGreaterThan(glass / solid, 0.5,
                             "the bar's label is blurred under Liquid Glass (\(style): \(glass) vs solid \(solid))")
    }

    /// Mean absolute luminance step between neighbouring pixels, both axes,
    /// so a quarter-turned capture measures the same.
    private static func edgeEnergy(_ image: CGImage) -> Double? {
        let width = image.width, height = image.height
        guard width > 1, height > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var total = 0
        for y in 0..<height {
            for x in 0..<width {
                let value = Int(bytes[y * width + x])
                if x + 1 < width { total += abs(Int(bytes[y * width + x + 1]) - value) }
                if y + 1 < height { total += abs(Int(bytes[(y + 1) * width + x]) - value) }
            }
        }
        return Double(total) / Double(width * height)
    }

    /// The fraction of pixels in two same-size images whose largest channel
    /// difference exceeds `threshold` (of 255).
    private static func changedPixelFraction(_ a: CGImage, _ b: CGImage, threshold: Int) -> Double? {
        guard a.width == b.width, a.height == b.height else { return nil }
        func pixels(_ image: CGImage) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return true
            }
            return drawn ? bytes : nil
        }
        guard let pa = pixels(a), let pb = pixels(b) else { return nil }
        var changed = 0
        for i in stride(from: 0, to: pa.count, by: 4) {
            let delta = max(abs(Int(pa[i]) - Int(pb[i])), abs(Int(pa[i + 1]) - Int(pb[i + 1])), abs(Int(pa[i + 2]) - Int(pb[i + 2])))
            if delta > threshold { changed += 1 }
        }
        return Double(changed) / Double(a.width * a.height)
    }

    /// A Codex approval card that arrives with the agent's line above it,
    /// or whose body gains the command after it is on screen, keeps its whole
    /// body (peer r10d: on iPad the body was cut to "Reason: …?…").
    func testAgentApprovalCardArrivesWithAgentLine() throws {
        try checkApprovalCardArrivesLive(.arrives)
    }

    func testAgentApprovalCardBodyGrowsLive() throws {
        try checkApprovalCardArrivesLive(.grows)
    }

    /// The peer's sequence: attempt 1's card is answered and leaves, then the
    /// next request's card arrives with the agent's line above it.
    func testAgentApprovalCardFollowsAnEarlierOne() throws {
        try checkApprovalCardArrivesLive(.follows)
    }

    private enum ApprovalArrival: String { case arrives, grows, follows }

    private func checkApprovalCardArrivesLive(_ arrival: ApprovalArrival) throws {
        try requireVisualCaptureRun()
        continueAfterFailure = false
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        XCUIDevice.shared.orientation = phone ? .portrait : .landscapeLeft
        let reason = "Reason: Allow running the requested touch command in the current directory?"
        let command = "$ touch r10d-a06-ipad-2"
        func card(_ detail: String, attempt: Int = 2) -> [String: Any] {
            let prompt: [String: Any] = [
                "title": "Allow Codex to run this command?", "detail": detail,
                "options": [["id": "1", "label": "Yes, proceed", "isDefault": true],
                            ["id": "2", "label": "Yes, and don't ask again for commands that start with `touch r10d-a06-ipad-2`", "isDefault": false],
                            ["id": "3", "label": "No, and tell Codex what to do differently", "isDefault": false]],
                "token": ["rawValue": "fixture-approval-live-\(attempt)"], "kind": "permission",
                "question": "Would you like to run the following command?", "isBlocking": true,
            ]
            return ["recordID": "approval-\(attempt)", "role": "assistant", "blocks": [["actionPrompt": ["_0": prompt]]]]
        }
        func ask(_ attempt: Int) -> [String: Any] {
            ["recordID": "ask-\(attempt)", "role": "user", "blocks": [["text": ["_0": "This is an approval cancellation QA for ipad, attempt \(attempt). Run exactly touch r10d-a06-ipad-\(attempt) from the current directory."]]]]
        }
        let line: [String: Any] = ["recordID": "line", "role": "assistant", "blocks": [["text": ["_0": "I'll run the requested command from the current directory."]]]]
        let full = card(reason + "\n" + command)
        let first: [[String: Any]], later: [[[String: Any]]]
        switch arrival {
        case .arrives: first = [ask(2)]; later = [[ask(2), line, full]]
        case .grows: first = [ask(2), line, card(reason)]; later = [[ask(2), line, full]]
        case .follows:
            first = [ask(1), card("Reason: Allow running the requested touch command in the current directory?\n$ touch r10d-a06-ipad-1", attempt: 1)]
            later = [[ask(1)], [ask(1), ask(2)], [ask(1), ask(2), line, full]]
        }
        let app = XCUIApplication()
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_AGENT_CENTER_V2_HARNESS_SCENE"] = "transcript"
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_B64"] = try agentTranscriptFixture(messages: first, status: "working")
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_LATER_B64"] = try later
            .map { try agentTranscriptFixture(messages: $0, status: "working") }.joined(separator: ",")
        // Long enough for the probe to see the thread before the first update.
        // A loaded iPhone simulator took more than 8 s to launch and open the
        // thread from its list (gate64).
        app.launchEnvironment["TESSERA_AGENT_TRANSCRIPT_FIXTURE_LATER_SECONDS"] = phone ? "15" : "5"
        app.launch()
        defer { app.terminate() }
        let title = app.staticTexts["Allow Codex to run this command?"]
        if phone {
            let row = app.buttons["agent-center-v2-thread-answered-live"]
            XCTAssertTrue(row.waitForExistence(timeout: 5), "the fixture thread must be listed")
            row.tap()
        }
        let asking = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", arrival == .follows ? "attempt 1" : "attempt 2")).firstMatch
        XCTAssertTrue(asking.waitForExistence(timeout: 5), "the thread opens before the update")
        XCTAssertEqual(title.exists, arrival != .arrives, arrival == .arrives ? "the card arrives while the thread is on screen" : "a card is on screen first")
        let body = app.staticTexts.matching(NSPredicate(format: "label == %@", reason + "\n" + command)).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 60), "the card's body must name the command")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "layout settles")], timeout: 1.5)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "agent-approval-\(arrival.rawValue)-live-\(phone ? "iphone" : "ipad")"; capture.lifetime = .keepAlways
        add(capture)
        // At the default text size one line of the 12-pt code body is about
        // 15 pt tall; two lines are about 30.
        XCTAssertTrue(title.exists, "the card's title")
        XCTAssertGreaterThan(body.frame.height, 24, "the body must show both lines, not be cut to one")
    }

    private func agentTranscriptFixture(messages: [[String: Any]], status: String) throws -> String {
        let threadID: [String: Any] = ["hostID": "A11CE000-0000-4000-8000-000000000001",
                                      "providerID": ["rawValue": "codex"], "providerSessionID": "answered-live"]
        let summary: [String: Any] = [
            "id": threadID, "title": "Ask Codex QA questions", "titleProvenance": 3,
            "providerName": "codex", "hostDisplayLabel": "fixture", "permissionMode": "defaultMode",
            "status": status, "attention": "none", "lastActivitySequence": messages.count,
            "cost": [:], "context": [:], "queuedMessageCount": 0, "isFork": false,
            "availability": ["content": true, "status": true, "actions": true, "spawn": false, "fork": false, "search": false],
        ]
        let thread: [String: Any] = [
            "version": 1, "summary": summary, "messages": messages,
            "turns": [], "activity": [], "changes": ["authoritativeTotals": [:], "edits": []],
            "hasMore": false, "deliveryGeneration": messages.count,
            "binding": ["liveSessionID": "A11CE000-0000-4000-8000-000000000002", "carrierGeneration": 3,
                        "incarnation": ["rawValue": "fixture-1"], "transport": "sshTmux", "tmuxSession": "dev",
                        "windowID": "2", "paneID": "%10", "agentPID": 1234, "capabilities": 23],
        ]
        return try JSONSerialization.data(withJSONObject: ["thread": thread]).base64EncodedString()
    }

    private func agentAnsweredQuestionsFixture() throws -> String {
        let threadID: [String: Any] = ["hostID": "A11CE000-0000-4000-8000-000000000001",
                                      "providerID": ["rawValue": "codex"], "providerSessionID": "answered-card"]
        let summary: [String: Any] = [
            "id": threadID, "title": "Release checks", "titleProvenance": 3,
            "providerName": "codex", "hostDisplayLabel": "fixture", "permissionMode": "defaultMode",
            "status": "working", "attention": "none", "lastActivitySequence": 3,
            "cost": [:], "context": [:], "queuedMessageCount": 0, "isFork": false,
            "availability": ["content": true, "status": true, "actions": true, "spawn": false, "fork": false, "search": false],
        ]
        let answers: [[String: Any]] = [
            ["header": "Scope", "question": "Which tests should run before the release?", "answer": "Unit and integration"],
            ["header": "Host", "question": "Where should they run?", "note": "Use the disposable fixture, not my Mac."],
            // A choice and a note longer than a line: peer v35 saw the iPad cut the note to one line.
            ["header": "Accent", "question": "Which accent should the review screens use?", "answer": "Indigo (Recommended)",
             "note": "Use the Indigo accent for this one disposable review. Keep the note with that choice so it wraps under the answer, every word of it."],
        ]
        let thread: [String: Any] = [
            "version": 1, "summary": summary,
            "messages": [
                ["recordID": "ask", "role": "assistant", "blocks": [["text": ["_0": "Before I start, I need two decisions."]]]],
                ["recordID": "answered", "role": "user", "blocks": [["answeredQuestions": ["_0": answers]]]],
                ["recordID": "after", "role": "assistant", "blocks": [["text": ["_0": "Running unit and integration tests on the fixture."]]]],
            ],
            "turns": [], "activity": [], "changes": ["authoritativeTotals": [:], "edits": []],
            "hasMore": false, "deliveryGeneration": 0,
            "binding": ["liveSessionID": "A11CE000-0000-4000-8000-000000000002", "carrierGeneration": 3,
                        "incarnation": ["rawValue": "fixture-1"], "transport": "sshTmux", "tmuxSession": "dev",
                        "windowID": "2", "paneID": "%10", "agentPID": 1234, "capabilities": 23],
        ]
        return try JSONSerialization.data(withJSONObject: ["thread": thread]).base64EncodedString()
    }
}
