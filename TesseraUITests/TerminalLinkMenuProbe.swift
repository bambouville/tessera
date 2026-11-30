import XCTest
import UIKit

/// Host-free visual/action proof. Only run through run-terminal-link-menu.sh.
final class TerminalLinkMenuProbe: XCTestCase {
    private var app: XCUIApplication!
    private var output: URL!
    private var results: [String] = []
    private var rowsChecked = 0
    private var failures = 0
    private var baseline: [String] = []

    private struct State: Decodable {
        let cellWidth, cellHeight, originX, originY, offsetY, maxOffsetY: CGFloat
        let columns, screenRows, firstDrawnRow, openCount, pasteboardChangeCount: Int
        let lines: [String]
        let lastOpen, pasteboard: String
        let historyRequests: Int
        let contentHeight, boundsHeight: CGFloat
    }

    private struct ProbeError: Error, CustomStringConvertible {
        let description: String
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TESSERA_LINK_MENU_RIG"] == "1",
                          "driven by scripts/uitest/run-terminal-link-menu.sh")
        continueAfterFailure = true
    }

    override func tearDownWithError() throws {
        app?.terminate()
    }

    func testTerminalLinkMenus() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["TESSERA_LINK_MENU_FIXTURE"],
              let directory = environment["TESSERA_LINK_MENU_OUTPUT"] else {
            throw ProbeError(description: "runner must supply fixture and output paths")
        }
        output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? writeResults() }

        // Same orientation operation as VisualCaptureProbe/testSetLandscapeOnly.
        XCUIDevice.shared.orientation = environment["TESSERA_LINK_MENU_DEVICE"] == "iphone" ? .portrait : .landscapeLeft
        usleep(500_000)
        app = XCUIApplication()
        app.launchArguments += [
            "-tessera.pref.terminalFontID", "jetbrains_mono", "-tessera.pref.fontSize", "16",
            "-tessera.pref.cursorBlink", "NO", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ] + skipsWhatsNewArguments
        app.launchEnvironment["TESSERA_SCROLL_HARNESS"] = "1"
        app.launchEnvironment["TESSERA_SCROLL_HARNESS_FIXTURE_FILE"] = fixture
        app.launchEnvironment["TESSERA_TERMINAL_LINK_MENU_PROBE"] = "1"
        app.launch()
        try require(terminal.waitForExistence(timeout: 20), "scroll harness did not appear")
        try wait("geometry/fixture did not become ready") { (try? self.state())?.lines.contains { $0.unicodeScalars.starts(with: "01 ".unicodeScalars) } == true }
        let geometry = try state()
        results.append("geometry cellWidth=\(geometry.cellWidth) cellHeight=\(geometry.cellHeight) columns=\(geometry.columns) screenRows=\(geometry.screenRows)")

        record("fixture-layout", expected: "all named rows intact, unique, and no overwritten tails") {
            try self.capture("fixture-layout")
            try self.validateFixtureLayout(geometry)
            return "fixture rows 01–20 intact; 03/04 are a soft wrap"
        }
        try require(failures == 0, "FIXTURE LAYOUT INVALID: no product checks ran; see fixture-layout in result.txt")

        record("ordinary", expected: "usual menu; no link items") {
            let point = try self.point(label: "03 ", text: "wrapped")
            try self.presentMenu(at: point)
            let labels = self.menuLabels()
            try self.capture("ordinary")
            try self.require(!Set(labels).isDisjoint(with: ["Paste", "Select", "Select All"])
                             && !labels.contains(where: { $0.hasPrefix("Open ") }) && !labels.contains("Copy Link"), "menu=\(labels)")
            self.baseline = labels
            try self.dismissMenu()
            return "menu=\(labels)"
        }
        record("single-tap", expected: "no Open event or menu") {
            let before = try self.state().openCount
            try self.point(label: "01 ", text: "http://example.com/plain").tap()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            let after = try self.state()
            try self.capture("single-tap")
            try self.require(after.openCount == before && self.menuLabels().isEmpty && self.app.state == .runningForeground,
                             "openCount=\(before)->\(after.openCount), menu=\(self.menuLabels())")
            return "openCount=\(before)->\(after.openCount); menu=[]"
        }

        let targets = [
            ("01", "http://example.com/plain", "example.com"), ("02", "https://example.com/secure", "example.com"),
            ("03", "https://example.com/wrap", "example.com"), ("04", "https://example.com/wrap", "example.com"),
            ("05", "https://example.com/trailing", "example.com"), ("06", "https://example.com/paren", "example.com"),
            ("07", "http://localhost:3000/path", "localhost:3000"), ("08", "https://localhost:5173/hidden?x=1#top", "localhost:5173"),
            ("09", "", ""), ("10", "", ""), ("11", "https://example.com/key", "example.com"),
            ("12", "", ""), ("13", "", ""),
            ("14", "http://Example.COM/a", "example.com"), ("15", "https://example.com/punct", "example.com"),
            ("16", "https://two.example/b", "two.example"), ("17", "", ""), ("18", "https://example.com/ab", "example.com"),
            ("19", "https://example.com/a", "example.com"), ("20", "", ""),
        ]
        for (label, target, host) in targets {
            record(label, expected: target.isEmpty ? "no link items; usual menu" : "Open \(host), Copy Link first; Safari=\(!["07", "08"].contains(label)); target=\(target)") {
                try self.exercise(label: label, target: target, host: host, loopback: ["07", "08"].contains(label))
            }
        }
        record("one-row-off-08", expected: "no link items on NONWEB directly below PREVIEW") {
            try self.ensureVisible("09 ")
            let snapshot = try self.state()
            let row = try self.row("08 ", in: snapshot)
            try self.require(snapshot.lines.indices.contains(row + 1) && snapshot.lines[row + 1].unicodeScalars.starts(with: "09 ".unicodeScalars), "fixture rows are not adjacent")
            let point = try self.coordinate(row: row + 1, column: 5, state: snapshot)
            try self.presentMenu(at: point)
            let labels = self.menuLabels()
            try self.capture("one-row-off-08")
            try self.require(!labels.contains(where: { $0.hasPrefix("Open ") }) && !labels.contains("Copy Link"), "menu=\(labels)")
            try self.dismissMenu()
            return "pressed row=\(row + 1), column=5; menu=\(labels)"
        }
        record("scrollback-01", expected: "history cell; target=http://example.com/plain") {
            try self.dismissMenu()
            let beforeHistory = try self.state()
            self.app.buttons["terminal-link-probe-history"].tap()
            let added = (try? self.wait("history", timeout: 5) {
                guard let now = try? self.state() else { return false }
                return now.historyRequests > beforeHistory.historyRequests && now.contentHeight > beforeHistory.contentHeight
            }) != nil
            let grown = try self.state()
            try self.require(added, "history was not added: requests=\(grown.historyRequests), lines=\(grown.lines.count), "
                + "content=\(grown.contentHeight), bounds=\(grown.boundsHeight), last=\(grown.lines.last ?? "")")
            for _ in 0..<12 {
                let snapshot = try self.state()
                let row = try self.row("01 ", in: snapshot)
                if self.isVisible(row: row, column: 5, state: snapshot) { break }
                self.terminal.swipeDown(velocity: .fast)
            }
            let snapshot = try self.state()
            let row = try self.row("01 ", in: snapshot)
            try self.require(row < snapshot.lines.count - snapshot.screenRows && snapshot.offsetY < snapshot.maxOffsetY - 1,
                             "row=\(row), offset=\(snapshot.offsetY), max=\(snapshot.maxOffsetY): not reading history")
            return try self.exercise(label: "01", target: "http://example.com/plain", host: "example.com", screenshotName: "scrollback-01")
        }
        try writeResults()
        XCTAssertGreaterThan(rowsChecked, 0)
        XCTAssertEqual(failures, 0, results.joined(separator: "\n"))
    }

    private var terminal: XCUIElement { app.descendants(matching: .any)["terminal-scroll-harness"].firstMatch }

    private func state() throws -> State {
        guard let value = terminal.value as? String, let data = value.data(using: .utf8) else {
            throw ProbeError(description: "harness has no JSON state")
        }
        return try JSONDecoder().decode(State.self, from: data)
    }

    private func validateFixtureLayout(_ snapshot: State) throws {
        for number in [1, 2, 3] + Array(5...20) {
            let label = String(format: "%02d ", number)
            let matches = snapshot.lines.indices.filter { snapshot.lines[$0].unicodeScalars.starts(with: label.unicodeScalars) }
            try require(matches.count == 1,
                        "FIXTURE LAYOUT: expected one row \(label), found \(matches.count); possible overwrite/collision")
        }
        let key = try row("11 ", in: snapshot)
        try require(unpaddedScalars(snapshot.lines[key]).elementsEqual("11 https://example.com/key".unicodeScalars),
                    "FIXTURE LAYOUT: row 11 has an overwritten tail: \(snapshot.lines[key])")
        let cjk = try row("19 ", in: snapshot)
        try require(snapshot.lines[cjk].unicodeScalars.filter { $0.value != 0x20 }.elementsEqual("19查看https://example.com/a".unicodeScalars),
                    "FIXTURE LAYOUT: row 19 is incomplete or overwritten: \(snapshot.lines[cjk])")
        let wrap = try row("03 ", in: snapshot)
        try require(snapshot.lines[wrap].unicodeScalars.last?.value == 0x68 && snapshot.lines.indices.contains(wrap + 1)
                    && snapshot.lines[wrap + 1].unicodeScalars.starts(with: "ttps://example.com/wrap".unicodeScalars),
                    "FIXTURE LAYOUT: rows 03/04 did not form the expected soft wrap")
        let dropped = try row("18 ", in: snapshot)
        try require(unpaddedScalars(snapshot.lines[dropped]).elementsEqual("18 https://example.com/ab".unicodeScalars),
                    "FIXTURE LAYOUT: row 18 must reflect SwiftTerm dropping U+200B: \(snapshot.lines[dropped])")
        let kept = try row("20 ", in: snapshot)
        // ZWNJ attaches to the preceding Character; test scalar membership.
        try require(snapshot.lines[kept].unicodeScalars.contains { $0.value == 0x200C }, "FIXTURE LAYOUT: row 20 lost retained U+200C")
    }

    // Strip only terminal padding. Character equality/canonical equivalence
    // must not hide a missing or extra scalar in a fixture row.
    private func unpaddedScalars(_ text: String) -> [Unicode.Scalar] {
        var scalars = Array(text.unicodeScalars)
        while scalars.last?.value == 0x20 { scalars.removeLast() }
        return scalars
    }

    private func row(_ label: String, in snapshot: State) throws -> Int {
        guard let row = snapshot.lines.firstIndex(where: { $0.unicodeScalars.starts(with: label.unicodeScalars) }) else {
            throw ProbeError(description: "missing fixture row \(label); lines=\(snapshot.lines)")
        }
        return row
    }

    private func ensureVisible(_ label: String, nextRow: Bool = false) throws {
        for _ in 0..<30 {
            let snapshot = try state()
            let index = try row(label, in: snapshot) + (nextRow ? 1 : 0)
            if isVisible(row: index, column: 5, state: snapshot) { return }
            let y = app.windows.firstMatch.frame.minY + snapshot.originY + (CGFloat(index) + 0.5) * snapshot.cellHeight
            let delta = max(-terminal.frame.height * 0.5, min(terminal.frame.height * 0.5, y - terminal.frame.midY))
            let from = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -delta)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        throw ProbeError(description: "could not reveal row " + label)
    }

    private func point(label: String, text: String) throws -> XCUICoordinate {
        try ensureVisible(label)
        let snapshot = try state()
        let row = try self.row(label, in: snapshot)
        guard let range = snapshot.lines[row].range(of: text) else {
            throw ProbeError(description: "missing text \(text) on \(label)")
        }
        // Fixture prefixes contain ASCII and Han (two terminal cells).
        let column = snapshot.lines[row][..<range.lowerBound].unicodeScalars.reduce(0) {
            $0 + ((0x4E00...0x9FFF).contains($1.value) ? 2 : 1)
        } + min(2, text.count - 1)
        return try coordinate(row: row, column: column, state: snapshot)
    }

    private func fixturePoint(_ label: String) throws -> XCUICoordinate {
        try ensureVisible(label == "04" ? "03 " : label + " ", nextRow: label == "04")
        let snapshot = try state()
        if label == "03" || label == "04" {
            let first = try row("03 ", in: snapshot)
            try require(snapshot.lines[first].unicodeScalars.last?.value == 0x68 && snapshot.lines.indices.contains(first + 1)
                        && snapshot.lines[first + 1].unicodeScalars.starts(with: "ttps://example.com/wrap".unicodeScalars), "fixture did not wrap across two rows")
            return try coordinate(row: first + (label == "04" ? 1 : 0),
                                  column: label == "03" ? snapshot.columns - 1 : 4, state: snapshot)
        }
        let text: String
        switch label {
        case "08": text = "PREVIEW"
        case "09": text = "NONWEB"
        case "10": text = "javascript:"
        case "12": text = "https://good.example"
        case "14": text = "HTTP://"
        case "16": text = "https://two."
        case "19": text = "https://example.com/a"
        default: text = label == "01" || label == "07" ? "http://" : "https://"
        }
        return try point(label: label + " ", text: text)
    }

    private func isVisible(row: Int, column: Int, state: State) -> Bool {
        let window = app.windows.firstMatch.frame
        let x = window.minX + state.originX + (CGFloat(column) + 0.5) * state.cellWidth
        let y = window.minY + state.originY + (CGFloat(row) + 0.5) * state.cellHeight
        return row >= state.firstDrawnRow && terminal.frame.intersection(window).contains(CGPoint(x: x, y: y))
    }

    private func coordinate(row: Int, column: Int, state: State) throws -> XCUICoordinate {
        try require(column >= 0 && column < state.columns && isVisible(row: row, column: column, state: state),
                    "cell outside visible grid: row=\(row) column=\(column), originY=\(state.originY), offset=\(state.offsetY)")
        return app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: state.originX + (CGFloat(column) + 0.5) * state.cellWidth,
            dy: state.originY + (CGFloat(row) + 0.5) * state.cellHeight))
    }

    private func exercise(label: String, target: String, host: String, loopback: Bool = false, screenshotName: String? = nil) throws -> String {
        try dismissMenu()
        let openTitle = "Open " + host
        try presentMenu(at: fixturePoint(label))
        let labels = menuLabels()
        try capture(screenshotName ?? label)
        if target.isEmpty {
            try require(!baseline.isEmpty && labels == baseline, "usual menu=\(baseline); observed=\(labels)")
            try require(!labels.contains(where: { $0.hasPrefix("Open ") }) && !menuItem("Copy Link").exists, "refused row has link items")
            try dismissMenu()
            return "menu=\(labels)"
        }
        try checkLinkMenu(openTitle: openTitle, loopback: loopback)
        // Paging to inspect Safari must not change which page we exercise Copy on.
        try dismissMenu()
        try presentMenu(at: fixturePoint(label))
        try require(menuItem(openTitle).exists && menuItem("Copy Link").exists, "missing link item; menu=\(labels)")
        let clipboardBefore = try state().pasteboardChangeCount
        menuItem("Copy Link").tap()
        try wait("clipboard mismatch or no write; expected=\(target)") {
            guard let snapshot = try? self.state() else { return false }
            return snapshot.pasteboard == target && snapshot.pasteboardChangeCount > clipboardBefore
        }
        let copied = try state().pasteboard
        try dismissMenu()
        let before = try state().openCount
        try presentMenu(at: fixturePoint(label))
        try require(Array(menuLabels().prefix(2)) == [openTitle, "Copy Link"], "second menu order=\(menuLabels())")
        menuItem(openTitle).tap()
        let expectedLog = "[Tessera][LinkHarness] open " + target
        try wait("missing Open event: \(expectedLog)") {
            guard let snapshot = try? self.state() else { return false }
            return snapshot.openCount == before + 1 && snapshot.lastOpen == expectedLog
        }
        return "menu=\(labels); pasteboard=\(copied); log=\(try state().lastOpen)"
    }

    private func checkLinkMenu(openTitle: String, loopback: Bool) throws {
        let firstPage = menuLabels()
        try require(Array(firstPage.prefix(2)) == [openTitle, "Copy Link"], "first page order=\(firstPage)")
        if loopback {
            try require(!menuItem("Open in Safari").exists, "loopback offered Safari; menu=\(firstPage)")
            // On phones UIKit may page the remaining system actions.
            if menuItem("Next Page").isHittable {
                menuItem("Next Page").tap()
                try require(!menuItem("Open in Safari").exists, "loopback offered Safari in overflow; menu=\(menuLabels())")
            }
            return
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            try require(Array(firstPage.prefix(3)) == [openTitle, "Copy Link", "Open in Safari"], "iPad menu order=\(firstPage)")
        } else if !menuItem("Open in Safari").isHittable {
            // A phone's horizontal edit menu can fit only Open and Copy.
            let next = menuItem("Next Page")
            try require(next.isHittable, "missing Safari and Next Page; menu=\(firstPage)")
            next.tap()
            try wait("Safari missing after paging; menu=\(self.menuLabels())") {
                self.menuItem("Open in Safari").isHittable
            }
        }
        try require(menuItem("Open in Safari").isHittable, "Safari missing; menu=\(menuLabels())")
    }

    // UIEditMenuInteraction exposes action leaves as buttons/menu items. The
    // harness's only other buttons have a reserved identifier prefix. Compare
    // actual visual order (top-to-bottom, then left-to-right), not title sorting.
    private func menuLabels() -> [String] {
        let leaves = (app.buttons.allElementsBoundByIndex + app.menuItems.allElementsBoundByIndex)
            .filter { !$0.identifier.hasPrefix("terminal-link-probe-") && !$0.label.isEmpty && $0.isHittable }
            .sorted {
                if abs($0.frame.midY - $1.frame.midY) > min($0.frame.height, $1.frame.height) / 2 {
                    return $0.frame.minY < $1.frame.minY
                }
                return $0.frame.minX < $1.frame.minX
            }
        var seen = Set<String>()
        return leaves.compactMap {
            let key = $0.label + NSCoder.string(for: $0.frame)
            return seen.insert(key).inserted ? $0.label : nil
        }
    }

    private func menuItem(_ title: String) -> XCUIElement {
        let button = app.buttons[title].firstMatch
        if button.exists { return button }
        return app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func presentMenu(at point: XCUICoordinate) throws {
        point.press(forDuration: 1.2)
        try wait("edit menu never appeared") { !self.menuLabels().isEmpty }
    }

    private func dismissMenu() throws {
        if !menuLabels().isEmpty { app.buttons["terminal-link-probe-dismiss"].tap() }
        try wait("edit menu did not dismiss") { self.menuLabels().isEmpty }
    }

    private func capture(_ name: String) throws {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "terminal-link-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
        try screenshot.pngRepresentation.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private func record(_ label: String, expected: String, operation: () throws -> String) {
        rowsChecked += 1
        let observed: String
        let passed: Bool
        do {
            observed = try operation()
            passed = true
        } catch {
            observed = String(describing: error).replacingOccurrences(of: "\n", with: " ")
            passed = false
            failures += 1
            try? capture(label + "-failure")
            try? dismissMenu()
        }
        results.append("\(label)\texpected=\(expected)\tobserved=\(observed)\t\(passed ? "PASS" : "FAIL")")
        do { try writeResults() } catch { XCTFail("cannot write result.txt: \(error)") }
    }

    private func writeResults() throws {
        try (results + ["rows_checked=\(rowsChecked) failures=\(failures)"]).joined(separator: "\n")
            .appending("\n").write(to: output.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
    }

    private func wait(_ message: String, timeout: TimeInterval = 10, until condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        throw ProbeError(description: message + "; state=" + String(describing: terminal.value))
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProbeError(description: message) }
    }
}
