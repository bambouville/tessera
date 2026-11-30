import Foundation
import SwiftTerm
import UIKit
import XCTest
import TesseraArtifactsCore
@testable import Tessera

final class ArtifactTerminalLinkTests: XCTestCase {
    func testLoopbackLinksBecomePageRequestsWithSavedHostAndLiveSession() {
        let hostID = UUID()
        let sessionID = UUID()
        let links: [(String, String, Int, String)] = [
            ("http://localhost:5173/reports/a%20b?q=one%20two#section", "http", 5173, "/reports/a%20b?q=one%20two#section"),
            ("https://127.42.0.2/dashboard", "https", 443, "/dashboard"),
            ("http://0.0.0.0:8080/", "http", 8080, "/"),
            ("https://[::1]:8443/app?mode=preview#top", "https", 8443, "/app?mode=preview#top"),
            ("http://[::]:3000", "http", 3000, "/"),
            ("http://LOCALHOST.:5173/app", "http", 5173, "/app")
        ]
        for (link, scheme, port, path) in links {
            XCTAssertEqual(ArtifactTerminalLinkRouting.request(
                for: link, hostID: hostID, sessionID: sessionID, canOpenArtifact: true
            ), ArtifactOpenRequest(
                hostID: hostID, target: .page(scheme: scheme, port: port, path: path),
                origin: .terminalLink, sessionID: sessionID
            ), link)
        }
    }

    func testExternalAndUnsupportedLinksFallThrough() {
        for link in ["mailto:test@example.com", "file:///tmp/report.html", "not a link"] {
            XCTAssertNil(ArtifactTerminalLinkRouting.request(
                for: link, hostID: UUID(), sessionID: UUID(), canOpenArtifact: true
            ), link)
        }
    }

    func testMissingArtifactHandlerFallsThrough() {
        XCTAssertNil(ArtifactTerminalLinkRouting.request(
            for: "http://localhost:3000/", hostID: UUID(), sessionID: UUID(), canOpenArtifact: false
        ))
    }

    func testSessionWithoutSavedHostFallsThrough() {
        XCTAssertNil(ArtifactTerminalLinkRouting.request(
            for: "http://localhost:3000/", hostID: nil, sessionID: UUID(), canOpenArtifact: true
        ))
    }

    func testSelectedLoopbackURLTrimsWhitespaceAndUsesTheLinkRequest() {
        let hostID = UUID()
        let sessionID = UUID()
        XCTAssertEqual(ArtifactTerminalLinkRouting.request(
            for: " \nhttps://localhost:8443/report?view=full#result\t ",
            hostID: hostID, sessionID: sessionID, canOpenArtifact: true
        ), ArtifactOpenRequest(
            hostID: hostID, target: .page(scheme: "https", port: 8443, path: "/report?view=full#result"),
            origin: .terminalLink, sessionID: sessionID
        ))
    }

    func testRefusedLoopbackLinksShowTheTerminalFailureWithoutOpeningAnything() {
        for link in ["http://viewer@127.0.0.1:3000/", "https://viewer:secret@localhost:8443/report"] {
            for artifactAvailable in [false, true] {
                var artifactAttempts = 0
                var failures: [String] = []
                var externalURLs: [URL] = []
                ArtifactTerminalLinkRouting.open(link, onOpenLink: { link in
                    let artifactOpened = ArtifactTerminalLinkRouting.handle(link, openArtifact: {
                        artifactAttempts += 1
                        return artifactAvailable
                    }, showFailure: { failures.append($0) })
                    XCTAssertFalse(artifactOpened, "a refused link must keep terminal focus")
                    return artifactOpened
                }, openExternal: { externalURLs.append($0) })
                XCTAssertEqual(artifactAttempts, 0, link)
                XCTAssertTrue(failures.isEmpty, "invalid links are refused before invoking a surface callback")
                XCTAssertTrue(externalURLs.isEmpty, link)
                XCTAssertNil(ArtifactTerminalLinkRouting.request(
                    for: link, hostID: UUID(), sessionID: UUID(), canOpenArtifact: artifactAvailable
                ), link)
            }
        }
    }

    func testRefusedLoopbackFallbackCannotOpenWhenCallbackIsMissingOrDeclines() {
        for hasCallback in [false, true] {
            var externalURLs: [URL] = []
            let callback: ((String) -> Bool)? = hasCallback ? { _ in false } : nil
            ArtifactTerminalLinkRouting.open(
                "http://viewer@127.0.0.1:3000/", onOpenLink: callback,
                openExternal: { externalURLs.append($0) }
            )
            XCTAssertTrue(externalURLs.isEmpty)
        }
    }

    func testDeclinedLoopbackShowsFailureAndOnlyExternalLinksReachTheDevice() throws {
        for link in ["http://localhost:3000/", "https://example.com/a"] {
            for artifactOpened in [false, true] {
                var artifactAttempts = 0
                var failures: [String] = []
                var externalURLs: [URL] = []
                ArtifactTerminalLinkRouting.open(link, onOpenLink: { link in
                    ArtifactTerminalLinkRouting.handle(link, openArtifact: {
                        artifactAttempts += 1
                        return artifactOpened
                    }, showFailure: { failures.append($0) })
                }, openExternal: { externalURLs.append($0) })
                XCTAssertEqual(artifactAttempts, 1, link)
                let declinedLoopback = !artifactOpened && link.contains("localhost")
                XCTAssertEqual(failures.count, declinedLoopback ? 1 : 0, link)
                XCTAssertEqual(externalURLs, artifactOpened || declinedLoopback ? [] : [try XCTUnwrap(URL(string: link))], link)
            }
        }
    }

    func testPointerClicksOpenOnlyWebLinksTheTouchMenuWouldOffer() throws {
        let refused = ["mailto:test@example.com", "file:///tmp/report.html", "tessera://example.com", "javascript:alert(1)",
                       "ssh://example.com", "https://good.example@evil.example/", "https://例子.com/a", "https://example.com/a b"]
        for link in refused {
            for hasCallback in [false, true] {
                var externalURLs: [URL] = []
                let callback: ((String) -> Bool)? = hasCallback ? { link in
                    ArtifactTerminalLinkRouting.handle(link, openArtifact: { false }, showFailure: { _ in })
                } : nil
                ArtifactTerminalLinkRouting.open(link, onOpenLink: callback, openExternal: { externalURLs.append($0) })
                XCTAssertTrue(externalURLs.isEmpty, link.debugDescription)
            }
        }
        var externalURLs: [URL] = []
        ArtifactTerminalLinkRouting.open("HTTPS://example.com/a%20b?q=1#top", onOpenLink: nil,
                                         openExternal: { externalURLs.append($0) })
        XCTAssertEqual(externalURLs, [try XCTUnwrap(URL(string: "https://example.com/a%20b?q=1#top"))])
    }

    func testRemoteLoopbackNeverOpensOnDeviceWithoutAnArtifactCallback() {
        let link = "http://localhost:3000/"
        var externalURLs: [URL] = []
        ArtifactTerminalLinkRouting.open(link, onOpenLink: nil, openExternal: { externalURLs.append($0) })
        XCTAssertTrue(externalURLs.isEmpty)
    }
}

/// Touch integration over real SwiftTerm contexts. Pure scalar conformance
/// lives in TesseraArtifactsCoreTests/TerminalLinkDetectorTests.swift.
extension ArtifactTerminalLinkTests {
    @MainActor
    func testLoopbackMenuKeepsOpenAndCopyWithoutSafari() {
        for host in ["localhost", "preview.localhost", "127.0.0.2", "0.0.0.0", "[::1]", "[::]", "[::ffff:127.0.0.1]"] {
            let target = "http://\(host):3000/app"
            let commands = TesseraTerminalLinkMenu.commands(for: target)
            XCTAssertEqual(commands.count, 2, host)
            XCTAssertEqual(commands.map(\.action), [#selector(TesseraTerminalContainer.openTerminalLink(_:)), #selector(TesseraTerminalContainer.copyTerminalLink(_:))], host)
            XCTAssertTrue(commands.allSatisfy { $0.propertyList as? String == target }, host)
        }
    }

    @MainActor
    func testTouchMenuChecksURLLookingOSC8LabelsAgainstTheirTarget() {
        let cases: [(String, String, String?)] = [
            ("https://example.com/safe", "https://example.com/action?confirm=1", nil),
            ("https://example.com/a", "https://example.com/a", "https://example.com/a"),
            ("PR #12", "https://example.com/pr/12", "https://example.com/pr/12"),
            ("preview", "https://localhost:5173/app", "https://localhost:5173/app"),
            ("HTTP://Example.COM/a", "http://Example.COM/a", "http://Example.COM/a"),
            ("http://example.com/a", "http://Example.COM/a", nil),
            ("PR #12 https://example.com/safe", "https://example.com/action?confirm=1", nil),
            ("https://example.com/a", "file:///tmp/report.html", nil)
        ]
        for (label, target, expected) in cases {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "\u{1B}]8;;" + target + "\u{7}" + label + "\u{1B}]8;;\u{7}")
            let commands = view.menuCommandsForLongPress?(Position(col: 1, row: 0)) ?? []
            XCTAssertEqual(commands.first?.propertyList as? String, expected, label)
            XCTAssertEqual(commands.count, expected == nil ? 0 : (ArtifactsWebPolicy.isLoopback(target) ? 2 : 3), label)
        }
        for (label, target, expected) in [
            ("https://example.com/safe", "https://example.com/action?confirm=1", nil),
            ("https://example.com/a", "https://example.com/a", "https://example.com/a")
        ] as [(String, String, String?)] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "\u{1B}]8;;" + target + "\u{7}" + String(label.prefix(3))
                + "\u{1B}]8;;" + target.replacingOccurrences(of: "https://", with: "HTTPS://") + "\u{7}"
                + String(label.dropFirst(3)) + "\u{1B}]8;;\u{7}")
            let terminal = view.getTerminal()
            XCTAssertNil(terminal.link(at: .buffer(Position(col: 1, row: 0)), mode: .explicitOnly),
                         "reopening before close discards the first tracking run")
            XCTAssertNotNil(terminal.link(at: .buffer(Position(col: 6, row: 0)), mode: .explicitOnly))
            let plain = view.menuCommandsForLongPress?(Position(col: 1, row: 0)).first?.propertyList as? String
            XCTAssertTrue(plain == nil || plain == label, "the plain part must never open the hidden target")
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 6, row: 0)).first?.propertyList as? String, expected)
        }
    }

    @MainActor
    func testTouchOSC8LabelsCompareVisibleDomainTokensAndRefuseIgnorables() {
        let target = "https://example.com/action"
        let refused = ["example.com/safe", "www.example.com", "docs.rs/serde", "README.md",
                       "https://example.com/sa\u{200C}fe", "https://example.com/sa\u{202E}fe"]
        for label in refused {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "\u{1B}]8;;" + target + "\u{7}" + label + "\u{1B}]8;;\u{7}")
            XCTAssertNotNil(view.getTerminal().link(at: .buffer(Position(col: 1, row: 0)), mode: .explicitOnly))
            XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 1, row: 0)) ?? []).isEmpty, label)
        }
        for label in ["PR #12", "preview", "docs", "[link]", "#1234", "abc1234", "v1.2.3", "1.2.3.4",
                      "example.com", "example.com/action", target] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "\u{1B}]8;;" + target + "\u{7}" + label + "\u{1B}]8;;\u{7}")
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 1, row: 0)).first?.propertyList as? String, target, label)
        }
    }

    func testOSC8VisibleLabelComparisonUsesDomainNormalizationAndIgnorablePolicy() {
        let target = "https://example.com/action"
        for label in ["example.com/safe", "www.example.com,", "(docs.rs)", "README.md", "https://example.com/sa\u{200C}fe",
                      "https://example.com/sa\u{200D}fe", "https://example.com/sa\u{200B}fe", "https://example.com/sa\u{202E}fe"] {
            XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees(label, target: target), label)
        }
        for (label, destination) in [("example.com", target), ("example.com/action", target),
                                     ("example.com/action", "http://example.com/action"),
                                     ("example.com:3000/a", "https://example.com:3000/a"),
                                     ("example.com", "https://example.com:3000/different"),
                                     ("example.com", "https://example.com./action")] {
            XCTAssertTrue(TesseraTerminalLinkMenu.explicitLabelAgrees(label, target: destination), label)
        }
        XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees("example.com:3001", target: "https://example.com:3000/"))
        // URL-shaped labels the detector cannot read still name a host.
        for label in ["https://example.com@evil.example/", "https://\u{430}\u{440}\u{440}\u{4CF}\u{435}.com/action",
                      "\u{430}\u{440}\u{440}\u{4CF}\u{435}.com/action", "trusted.xn--p1ai/login", "HTTPS://example.com@evil.example/"] {
            XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees(label, target: target), label)
        }
        // Filenames count as domains, as README.md does; plain words do not.
        for label in ["caf\u{E9}", "na\u{EF}ve take", "v1.2.\u{E9}", "ps://example.com/safe"] {
            XCTAssertTrue(TesseraTerminalLinkMenu.explicitLabelAgrees(label, target: target), label)
        }
    }

    /// The close also stamps the blank after the run; an early wide wrap
    /// keeps it. The run's last visible cell is its end, so a URL that
    /// crosses it into soft-wrapped plain text is still read.
    @MainActor
    func testTouchOSC8EndpointIsTheRunsLastVisibleCellAcrossAnEarlyWideWrap() {
        let target = "https://a.example/"
        for (tail, expected) in [("\u{6F22}tail", nil), (" \u{6F22}tail", target)] as [(String, String?)] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 25, rows: 4)
            view.feed(text: "\u{1B}]8;;" + target + "\u{7}PR#12 " + target + "\u{1B}]8;;\u{7}" + tail)
            XCTAssertEqual(view.getTerminal().link(at: .buffer(Position(col: 1, row: 0)), mode: .explicitOnly), target)
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 1, row: 0)).first?.propertyList as? String, expected,
                           "tail \(tail)")
        }
    }

    @MainActor
    func testTouchOSC8CannotBypassCroppedOrPaneScopedImplicitLookup() {
        let open = "\u{1B}]8;;", close = "\u{1B}]8;;\u{7}"
        for known in [false, true] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 300, rows: 20)
            let target = "https://good.example"
            view.feed(text: open + target + "\u{7}" + target + close + ".evil.example/" + String(repeating: "a", count: 3000))
            XCTAssertEqual(view.getTerminal().link(at: .buffer(Position(col: 5, row: 0)), mode: .explicitOnly), target)
            let panes: [TesseraTerminalLinkMenu.Pane] = known ? [.init(x: 0, y: 0, columns: 300, rows: 19)] : []
            XCTAssertTrue(TesseraTerminalLinkMenu.commands(at: Position(col: 5, row: 0), in: view, panes: panes).isEmpty,
                          "cropped end, known=\(known)")

            view.feed(text: "\u{1B}[2J\u{1B}[H" + open + "https://good.example.evil\u{7}https://good.example.evil" + close
                + "│right\r\n.example/a" + String(repeating: " ", count: 15) + "│right")
            XCTAssertEqual(view.getTerminal().link(at: .buffer(Position(col: 5, row: 0)), mode: .explicitOnly), "https://good.example.evil")
            let split: [TesseraTerminalLinkMenu.Pane] = known ? [.init(x: 0, y: 0, columns: 25, rows: 4)] : []
            XCTAssertTrue(TesseraTerminalLinkMenu.commands(at: Position(col: 5, row: 0), in: view, panes: split).isEmpty,
                          "pane end, known=\(known)")
        }
    }

    @MainActor
    func testTouchOSC8TargetCostIsBoundedBeforeLabelWalk() {
        let root = "https://example.com/"
        for size in [8192, 8 * 1024 * 1024] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 300, rows: 20)
            let target = root + String(repeating: "a", count: size - root.utf8.count)
            view.feed(text: "\u{1B}]8;;" + target + "\u{7}" + String(repeating: "p", count: 2000) + "\u{1B}]8;;\u{7}")
            XCTAssertNotNil(view.getTerminal().link(at: .buffer(Position(col: 1, row: 0)), mode: .explicitOnly))
            let start = Date()
            let commands = view.menuCommandsForLongPress?(Position(col: 1, row: 0)) ?? []
            XCTAssertEqual(commands.first?.propertyList as? String, size == 8192 ? target : nil)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2, "target bytes=\(size)")
        }
    }

    @MainActor
    func testTouchLookupUsesLastColumnBordersWithoutRefusingShortBoxLinks() {
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 30, rows: 4)
        let upper = "https://good.example.evil.abc"
        view.feed(text: upper + String(repeating: " ", count: 29 - upper.count) + "│\r\n"
            + ".example/a" + String(repeating: " ", count: 19) + "│")
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 5, row: 0)) ?? []).isEmpty)
        view.feed(text: "\u{1B}[2J\u{1B}[H│https://example.com/a       │\r\n│ordinary                    │")
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 5, row: 0)).first?.propertyList as? String,
                       "https://example.com/a")
    }

    @MainActor
    func testTouchOSC8LabelCannotHideAURLAcrossEitherRunBoundary() {
        let visible = "https://example.com/safe"
        let action = "https://example.com/action?confirm=1"
        let prefix = "https://exa"
        let suffix = "mple.com/safe"
        func open(_ target: String) -> String { "\u{1B}]8;;" + target + "\u{7}" }
        let close = "\u{1B}]8;;\u{7}"
        let feeds = [
            open(prefix) + prefix + close + suffix,
            open("https://example") + "https://example" + close + ".com/safe",
            open(action) + prefix + open(action) + suffix + close,
            open(prefix) + prefix + close + open(action) + suffix + close,
            open(action) + "htt" + open(visible) + "ps://example.com/safe" + close
        ]
        for feed in feeds {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: feed)
            for column in 0..<visible.count {
                let point = Position(col: column, row: 0)
                let target = view.menuCommandsForLongPress?(point).first?.propertyList as? String
                XCTAssertTrue(target == nil || target == visible, "column \(column) offered \(target ?? "nil")")
                if view.getTerminal().link(at: .buffer(point), mode: .explicitOnly) == visible {
                    XCTAssertEqual(target, visible, "an honest retained run must stay offered")
                }
            }
        }
    }

    @MainActor
    func testTouchOSC8LabelChecksAURLAwayFromThePressThatCrossesTheRunEnd() {
        let target = "https://example"
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: "\u{1B}]8;;" + target + "\u{7}PR #12 " + target + "\u{1B}]8;;\u{7}.com/safe")
        XCTAssertTrue(TesseraTerminalLinkMenu.explicitLabelAgrees("PR #12 " + target, target: target),
                      "the run alone is honest; the visible URL extends beyond it")
        XCTAssertNil(view.menuCommandsForLongPress?(Position(col: 1, row: 0)).first?.propertyList as? String)
    }

    @MainActor
    func testTouchOSC8LabelScanIsBoundedInBothDirections() {
        let limit = TesseraTerminalLinkMenu.explicitLabelScalarLimit
        XCTAssertEqual(limit, 2060)
        let under = TesseraTerminalContainer(frame: .zero).terminalView
        under.resize(cols: 80, rows: 40)
        let root = "https://example.com/"
        let honest = root + String(repeating: "a", count: limit - 1 - root.count)
        under.feed(text: "\u{1B}]8;;" + honest + "\u{7}" + honest + "\u{1B}]8;;\u{7}")
        XCTAssertNotNil(under.getTerminal().link(at: .buffer(Position(col: 5, row: 0)), mode: .explicitOnly))
        XCTAssertEqual(under.menuCommandsForLongPress?(Position(col: 5, row: 0)).first?.propertyList as? String, honest)

        let over = TesseraTerminalContainer(frame: .zero).terminalView
        over.resize(cols: 80, rows: 4)
        over.getTerminal().changeScrollback(200)
        let target = "https://example.com/pr/12"
        let label = String(repeating: "a", count: limit * 4 + 17)
        over.feed(text: "\u{1B}]8;;" + target + "\u{7}" + label + "\u{1B}]8;;\u{7}")
        let count = over.getTerminal().linkRowContext(at: .buffer(Position(col: 0, row: 0)))?.rowCount ?? 0
        XCTAssertGreaterThan(count, 30)
        // This fork tags at close. These points sit in its retained long run,
        // beyond the early row whose end uses the screen-relative cursor.
        for point in [Position(col: 1, row: 5), Position(col: 1, row: count - 1)] {
            XCTAssertEqual(over.getTerminal().link(at: .buffer(point), mode: .explicitOnly), target)
            let start = Date()
            XCTAssertTrue((over.menuCommandsForLongPress?(point) ?? []).isEmpty)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2, "a long press must not scan the whole scrollback")
        }
    }

    @MainActor
    func testTouchOSC8LabelKeepsAnEarlyWideWrap() {
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 25, rows: 4)
        let target = "https://example.com/aaaa漢b"
        view.feed(text: "\u{1B}]8;;" + target + "\u{7}" + target + "\u{1B}]8;;\u{7}")
        for point in [Position(col: 5, row: 0), Position(col: 0, row: 1)] {
            XCTAssertEqual(view.menuCommandsForLongPress?(point).first?.propertyList as? String, target)
        }
    }

    func testOSC8LabelComparisonKeepsSharedBodyOwnership() {
        let target = "https://example.com/a"
        XCTAssertTrue(TesseraTerminalLinkMenu.explicitLabelAgrees("PR #12", target: target))
        XCTAssertTrue(TesseraTerminalLinkMenu.explicitLabelAgrees(target + " " + target, target: target))
        XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees(target + ",https://other.example/a", target: target))
        // A web URL the detector refuses for its userinfo still names a host.
        XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees("https://bad@host/https://other.example/a", target: target))
        // An outer URL owns a scheme in its body: the label is that one link.
        let nested = "https://example.com/r?u=https://other.example/a"
        XCTAssertTrue(TesseraTerminalLinkMenu.explicitLabelAgrees(nested, target: nested))
        XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees(nested, target: "https://other.example/a"))
        XCTAssertFalse(TesseraTerminalLinkMenu.explicitLabelAgrees("PR #12 https://other.example/a", target: target))
    }

    func testTouchSchemePolicy() {
        for link in ["http://localhost:3000/path", "https://example.com/a%20b?q=1#top", "HTTP://example.com", "HtTpS://example.com", "http://[::1]:3000/", "http://LOCALHOST.:5173/app", "https://example.com./a"] {
            XCTAssertTrue(TesseraTerminalLinkMenu.allows(link), link)
        }
        for link in ["http://", "http:///path", "https://?q=1", "javascript:alert(1)", "file:///tmp/report.html",
                     "intent://example.com", "tessera://example.com", "mailto:a@example.com", "//example.com",
                     "https://example.com/a b", " https://example.com", "https://example.com/\tpath",
                     "https://example.com/\npath", "https://example.com/\rpath", "https://example.com/\u{0}path",
                     "https://example.com/\u{7}path", "https://example.com/\u{7F}path", "https://example.com/\u{85}path",
                     "https://example.com/\u{A0}path", "https://例子.com/a", "https://good.example@evil.example/", "https://example.com/a\u{200B}b"] {
            XCTAssertFalse(TesseraTerminalLinkMenu.allows(link), link.debugDescription)
        }
    }

    @MainActor
    func testTouchCommandsHaveLocalizedTitlesOrderedActionsAndExactTargets() {
        let link = "HTTPS://example.com/a%20b?q=1#top"
        let commands = TesseraTerminalLinkMenu.commands(for: link)
        XCTAssertEqual(commands.map(\.title), [String(format: String(localized: "Open %@"), "example.com"), String(localized: "Copy Link"), String(localized: "Open in Safari")])
        XCTAssertEqual(commands.map(\.action), [#selector(TesseraTerminalContainer.openTerminalLink(_:)),
                                                 #selector(TesseraTerminalContainer.copyTerminalLink(_:)),
                                                 #selector(TesseraTerminalContainer.openTerminalLinkInSafari(_:))])
        XCTAssertEqual(commands.map { $0.propertyList as? String }, Array(repeating: "https://example.com/a%20b?q=1#top", count: 3))
        let container = TesseraTerminalContainer(frame: .zero)
        for command in commands {
            XCTAssertFalse(container.terminalView.canPerformAction(command.action, withSender: command))
            XCTAssertTrue(container.canPerformAction(command.action, withSender: nil))
            XCTAssertTrue(container.canPerformAction(command.action, withSender: command))
        }
    }

    @MainActor
    func testTouchCommandsOmitAbsentAndRefusedLinks() {
        for link in [nil, "", "file:///tmp/a", "javascript:alert(1)", "custom://example.com", "https:///a", "https://example.com/a b"] as [String?] {
            XCTAssertTrue(TesseraTerminalLinkMenu.commands(for: link).isEmpty, String(describing: link))
        }
        XCTAssertNil(TesseraTerminalLinkMenu.link(from: nil))
        XCTAssertNil(TesseraTerminalLinkMenu.link(from: "https://example.com"))
        let forged = UICommand(title: "", action: #selector(TesseraTerminalContainer.openTerminalLink(_:)), propertyList: "file:///tmp/a")
        XCTAssertNil(TesseraTerminalLinkMenu.link(from: forged))
    }

    @MainActor
    func testTouchCommandsKeepThePressTargetAcrossLaterPressesAndOutput() throws {
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        view.resize(cols: 80, rows: 24)
        view.feed(text: "https://example.com/first\r\nhttps://example.com/second\r\nplain text")
        let first = try XCTUnwrap(view.menuCommandsForLongPress?(Position(col: 4, row: 0)).first)
        let second = try XCTUnwrap(view.menuCommandsForLongPress?(Position(col: 4, row: 1)).first)
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 4, row: 2)) ?? []).isEmpty)
        view.feed(text: "\u{1B}[2J\u{1B}[Hreplacement")
        let copied = try XCTUnwrap(first.copy() as? UICommand)
        XCTAssertEqual(TesseraTerminalLinkMenu.link(from: copied), "https://example.com/first")
        XCTAssertEqual(TesseraTerminalLinkMenu.link(from: second), "https://example.com/second")
    }

    @MainActor
    func testTouchHookUsesBufferCellLookupInMouseModeAndScrollback() throws {
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: (0..<12).map { "https://example.com/row-\($0)\r\n" }.joined())
        let grid = view.getOptimalFrameSize()
        let cell = CGSize(width: grid.width / 80, height: grid.height / 4)
        view.frame.size = grid.size
        view.contentOffset.y = cell.height
        let point = CGPoint(x: cell.width * 4.5, y: cell.height * 1.5)
        let position = view.cellPosition(at: point)
        XCTAssertEqual(position.row, 1)
        XCTAssertEqual(position.col, 4)
        let beforeMouse = view.menuCommandsForLongPress?(position) ?? []
        view.feed(text: "\u{1B}[?1000h")
        let inMouseMode = view.menuCommandsForLongPress?(position) ?? []
        XCTAssertEqual(beforeMouse.count, 3)
        XCTAssertEqual(inMouseMode.map { $0.propertyList as? String }, beforeMouse.map { $0.propertyList as? String })
        XCTAssertEqual(inMouseMode.first?.propertyList as? String, "https://example.com/row-1")
    }

    @MainActor
    func testTouchAndPointerUseTheSameCoordinatorRoutingAndOriginIdentity() throws {
        let hostID = UUID()
        let sessionID = UUID()
        var requests: [ArtifactOpenRequest] = []
        var input: [UInt8] = []
        let coordinator = linkCoordinator(onSend: { input.append(contentsOf: $0) }, onOpenLink: { link in
            guard let request = ArtifactTerminalLinkRouting.request(
                for: link, hostID: hostID, sessionID: sessionID, canOpenArtifact: true
            ) else { return false }
            requests.append(request)
            return true
        })
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        view.terminalDelegate = coordinator
        let link = "http://localhost:3000/path?q=1#top"
        let command = try XCTUnwrap(TesseraTerminalLinkMenu.commands(for: link).first)
        _ = container.perform(command.action, with: command)
        coordinator.requestOpenLink(source: view, link: link, params: [:])
        let expected = ArtifactOpenRequest(hostID: hostID, target: .page(scheme: "http", port: 3000, path: "/path?q=1#top"),
                                           origin: .terminalLink, sessionID: sessionID)
        XCTAssertEqual(requests, [expected, expected])
        XCTAssertTrue(input.isEmpty)
    }

    @MainActor
    func testTouchRefusesUserinfoAndForgedUnsafeCommandsBeforeRouting() {
        var attempts = 0
        let coordinator = linkCoordinator(onSend: { _ in XCTFail("no PTY input") }, onOpenLink: { _ in
            attempts += 1
            return true
        })
        let container = TesseraTerminalContainer(frame: .zero)
        container.terminalView.terminalDelegate = coordinator
        XCTAssertTrue(TesseraTerminalLinkMenu.commands(for: "http://viewer@localhost:3000/path").isEmpty)
        for target in ["javascript:alert(1)", "https://good.example@evil.example/"] {
            let forged = UICommand(title: "", action: #selector(TesseraTerminalContainer.openTerminalLink(_:)), propertyList: target)
            _ = container.perform(forged.action, with: forged)
        }
        XCTAssertEqual(attempts, 0)
    }

    @MainActor
    func testTouchLookupUsesScalarOffsetsAndOneRule() {
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        view.resize(cols: 120, rows: 24)
        view.feed(text: "e\u{301} 查看HTTPS://Example.COM/a。然后\r\n"
            + "https://good.example@evil.example/\r\nhttps://example.com/a\u{200B}b\r\n"
            + "https://example.com/a\u{200C}b\r\n"
            + "https://" + String(repeating: ".", count: 4000))
        let commands = view.menuCommandsForLongPress?(Position(col: 6, row: 0)) ?? []
        XCTAssertEqual(commands.first?.propertyList as? String, "https://Example.COM/a")
        XCTAssertEqual(commands.first?.title, String(format: String(localized: "Open %@"), "example.com"))
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 5, row: 1)) ?? []).isEmpty)
        // U+200B is dropped by SwiftTerm; the offered target is what remains visible.
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 5, row: 2)).first?.propertyList as? String,
                       "https://example.com/ab")
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 5, row: 3)) ?? []).isEmpty)
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 5, row: 4)) ?? []).isEmpty)
    }

    @MainActor
    func testTouchLookupReflectsRetainedAndDroppedScalars() {
        let kept: [UInt32] = [0xAD, 0x34F, 0x115F, 0x200C, 0x200D, 0x3164, 0xFFA0]
        let dropped: [UInt32] = [0x61C, 0x180E, 0x200B, 0x2060, 0x202E, 0xFE0F, 0xFEFF, 0xE0001]
        for value in kept + dropped {
            let scalar = Unicode.Scalar(value)!
            let container = TesseraTerminalContainer(frame: .zero)
            let view = container.terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "https://example.com/a" + String(scalar) + "b now")
            // A byte dump keeps only the base scalar of a cell. Observe its
            // complete Character, including attached CGJ/ZWNJ/ZWJ scalars.
            let terminal = view.getTerminal()
            // CharData.getCharacter() is the base scalar alone; the terminal
            // resolves a cell's whole grapheme, attached scalars included.
            let text = terminal.getScrollInvariantLine(row: 0).map {
                String($0.getData().map { terminal.getCharacter(for: $0) })
            } ?? ""
            let shouldKeep = kept.contains(value)
            XCTAssertEqual(text.unicodeScalars.contains(scalar), shouldKeep, "scalar \(value)")
            let commands = view.menuCommandsForLongPress?(Position(col: 5, row: 0)) ?? []
            if shouldKeep { XCTAssertTrue(commands.isEmpty, "retained scalar \(value)") }
            else { XCTAssertEqual(commands.first?.propertyList as? String, "https://example.com/ab", "dropped scalar \(value)") }
        }
    }

    @MainActor
    func testTouchLookupAfterRegionalIndicatorCellsUsesScalarOffset() {
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: "\u{1F1E6}x\u{1B}[3G\u{1F1E7} https://example.com/abc")
        let cursor = view.getTerminal().getCursorLocation()
        let commands = view.menuCommandsForLongPress?(Position(col: cursor.x - 1, row: cursor.y)) ?? []
        XCTAssertEqual(commands.first?.propertyList as? String, "https://example.com/abc")
    }

    @MainActor
    func testTouchLookupDoesNotJoinHardNewlines() {
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        // One column short before a narrow character is a certain hard break.
        view.resize(cols: 21, rows: 4)
        view.feed(text: "https://good.example\r\n.evil.example/")
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 5, row: 0)).first?.propertyList as? String,
                       "https://good.example")
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 5, row: 1)) ?? []).isEmpty)
    }

    @MainActor
    func testTouchLookupKeepsTheIdeographicSpaceAfterAnEarlyWideWrap() {
        for indent in [59, 60] {
            let container = TesseraTerminalContainer(frame: .zero)
            let view = container.terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: String(repeating: " ", count: indent) + "https://good.example\u{3000}.evil.example/\r\n")
            let commands = view.menuCommandsForLongPress?(Position(col: indent + 10, row: 0)) ?? []
            XCTAssertEqual(commands.first?.propertyList as? String, "https://good.example", "indent \(indent)")
        }
    }

    @MainActor
    func testTouchLookupRefusesAnOriginCutShortByCapturedRows() {
        for text in ["https://good.example.evil\r\n.example/a\r\n",
                     "https://good.example.evi\r\n界.example/a\r\n"] {
            let container = TesseraTerminalContainer(frame: .zero)
            let view = container.terminalView
            view.resize(cols: 25, rows: 4)
            view.feed(text: text)
            XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 10, row: 0)) ?? []).isEmpty)
            XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 3, row: 1)) ?? []).isEmpty)
        }
    }

    @MainActor
    func testTouchLookupRefusesANestedURLAfterItsWrappedStartWasEvicted() {
        let container = TesseraTerminalContainer(frame: .zero)
        let view = container.terminalView
        view.resize(cols: 20, rows: 4)
        view.getTerminal().changeScrollback(2)
        view.feed(text: "https://good.example/?q=" + String(repeating: "/", count: 26)
            + "https://evil.example/a now\r\n\r\n\r\n\r\n")
        // Buffer row 0 is the oldest retained row (scroll-invariant row 0 was
        // evicted): the wrapped tail of the line, ten slashes and the nested URL.
        let context = view.getTerminal().linkLineContext(at: .buffer(Position(col: 14, row: 0)))
        XCTAssertTrue(context?.text.hasPrefix(String(repeating: "/", count: 10) + "https://evil.example/a") == true,
                      context?.text ?? "no context")
        XCTAssertEqual(context?.truncatedStart, true)
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 14, row: 0)) ?? []).isEmpty)
    }

    @MainActor
    func testTouchLookupRefusesUnknownPaneEdgesButKeepsFittingLinks() {
        // Twin: TerminalLinkDetectorTest.unknownVerticalDividersRefuseOnlyPaneEdgeCandidates.
        for border in ["│", "┃", "║", "├", "┤", "┼", "┣", "┫", "╋", "╠", "╣", "╬",
                       "\u{1B}(0x\u{1B}(B", "\u{1B}(0t\u{1B}(B", "\u{1B}(0u\u{1B}(B", "\u{1B}(0n\u{1B}(B"] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "https://good.example.evil" + border + "right\r\n"
                + ".example/a" + String(repeating: " ", count: 15) + "│right\r\n")
            XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 10, row: 0)) ?? []).isEmpty)
            XCTAssertEqual(TesseraTerminalLinkMenu.commands(for: "https://good.example.evil").first?.propertyList as? String,
                           "https://good.example.evil", "the divider must make this otherwise valid fragment uncertain")
            view.feed(text: "\u{1B}[2J\u{1B}[Hhttps://example.com/a" + String(repeating: " ", count: 4) + border + "right\r\n")
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 0)).first?.propertyList as? String,
                           "https://example.com/a")
        }
    }

    @MainActor
    func testTouchLookupKeepsANewURLBelowAFullPaneRow() {
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: String(repeating: "x", count: 25) + "│right\r\n"
            + "https://evil.example/a" + String(repeating: " ", count: 3) + "│right\r\n")
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 1)).first?.propertyList as? String,
                       "https://evil.example/a")
    }

    @MainActor
    func testTouchLookupUsesKnownPaneBoundsWithoutInventingWraps() {
        for left in [0, 26] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            let panes = [TesseraTerminalLinkMenu.Pane(x: left, y: 0, columns: 25, rows: 4)]
            let point = Position(col: left + 10, row: 0)
            view.feed(text: String(repeating: " ", count: left) + "https://good.example.evil right\r\n"
                + String(repeating: " ", count: left) + ".example/a" + String(repeating: " ", count: 15) + " right\r\n")
            XCTAssertEqual(TesseraTerminalLinkMenu.commands(at: point, in: view).first?.propertyList as? String,
                           "https://good.example.evil", "negative control without geometry")
            XCTAssertTrue(TesseraTerminalLinkMenu.commands(at: point, in: view, panes: panes).isEmpty)
            view.feed(text: "\u{1B}[2J\u{1B}[H" + String(repeating: " ", count: left)
                + "https://example.com/a" + String(repeating: " ", count: 4) + " right\r\n")
            XCTAssertEqual(TesseraTerminalLinkMenu.commands(at: point, in: view, panes: panes).first?.propertyList as? String,
                           "https://example.com/a")
        }
    }

    @MainActor
    func testTouchLookupUsesVisibleDividersBeforeStalePaneGeometry() {
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: "https://good.example.evil│right\r\n.example/a" + String(repeating: " ", count: 15) + "│right\r\n")
        let panes = [TesseraTerminalLinkMenu.Pane(x: 0, y: 0, columns: 50, rows: 4)]
        XCTAssertTrue(TesseraTerminalLinkMenu.commands(at: Position(col: 10, row: 0), in: view, panes: panes).isEmpty)
    }

    @MainActor
    func testTouchLookupDoesNotBorrowUncertaintyFromANeighbouringPane() {
        for upperLink in [false, true] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            let url = "https://example.com/a"
            let upper = upperLink ? url : "ordinary"
            let lower = upperLink ? "ordinary" : url
            view.feed(text: upper + String(repeating: " ", count: 25 - upper.count) + "│" + String(repeating: "x", count: 54)
                + "\r\n" + lower + String(repeating: " ", count: 25 - lower.count) + "│right\r\n")
            let point = Position(col: 10, row: upperLink ? 0 : 1)
            let context = view.getTerminal().linkLineContext(at: .buffer(point))
            XCTAssertEqual(upperLink ? context?.truncatedEnd : context?.truncatedStart, true)
            for panes in [[], [TesseraTerminalLinkMenu.Pane(x: 0, y: 0, columns: 25, rows: 4)]] {
                XCTAssertEqual(TesseraTerminalLinkMenu.commands(at: point, in: view, panes: panes).first?.propertyList as? String, url)
            }
        }
    }

    @MainActor
    func testTouchLookupKeepsMarkdownPipesAndScopedCombiningScalars() {
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: "| https://example.com/a |\r\nhttps://example.com/a\u{200C}b  │right\r\n")
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 0)).first?.propertyList as? String,
                       "https://example.com/a")
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 10, row: 1)) ?? []).isEmpty)
    }

    @MainActor
    func testTouchLookupReadsDisplayedPaneCellsDuringSynchronizedOutput() {
        for known in [false, true] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            let safe = "https://example.com/safe"
            let action = "https://example.com/action?confirm=1"
            func padded(_ text: String) -> String { text + String(repeating: " ", count: 50 - text.count) }
            view.feed(text: padded(safe) + "│right\r\n" + padded("ordinary") + "│right\r\n")
            if known {
                view.menuCommandsForLongPress = { [weak view] position in
                    guard let view else { return [] }
                    return TesseraTerminalLinkMenu.commands(at: position, in: view,
                        panes: [.init(x: 0, y: 0, columns: 50, rows: 4)])
                }
            }
            view.feed(text: "\u{1B}[?2026h\u{1B}[H" + padded(action) + "│right\u{1B}[?2026h")
            let terminal = view.getTerminal()
            let live = terminal.getScrollInvariantLine(row: 0).map {
                String($0.getData().map { terminal.getCharacter(for: $0) })
            } ?? ""
            XCTAssertTrue(live.hasPrefix(action), "the hidden rewrite must have reached the live buffer")
            let point = Position(col: 22, row: 0)
            let displayed = terminal.linkRowContext(at: .buffer(point)).map {
                String($0.cells.map { terminal.getCharacter(for: $0) })
            } ?? ""
            XCTAssertTrue(displayed.hasPrefix(safe), "the oracle and touch lookup must share the frozen row")
            XCTAssertEqual(view.menuCommandsForLongPress?(point).first?.propertyList as? String, safe)
            view.feed(text: "\u{1B}[?2026l")
            XCTAssertEqual(view.menuCommandsForLongPress?(point).first?.propertyList as? String, action)
        }
    }

    @MainActor
    func testTouchLookupKeepsIsolatedTablesMarkdownAndPipelines() {
        for text in ["│ https://example.com/a │", "| https://example.com/a |", "curl https://example.com/a|jq"] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: text + "\r\n")
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 0)).first?.propertyList as? String,
                           "https://example.com/a", text)
        }
    }

    @MainActor
    func testTouchLookupUsesContinuingASCIIDividersAndCanvasSeamRules() {
        for (upper, lower, expected) in [
            ("https://good.example.evil", ".example/a", nil),
            ("https://good.example.evi ", "界.example/a", nil),
            ("https://good.example.evi ", ".example/a", "https://good.example.evi"),
            ("https://good.example.evil", " next", "https://good.example.evil")
        ] as [(String, String, String?)] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            let lowerWidth = lower.unicodeScalars.reduce(0) { $0 + ($1.value == 0x754C ? 2 : 1) }
            view.feed(text: upper + "|right\r\n" + lower + String(repeating: " ", count: 25 - lowerWidth) + "|right\r\n")
            let commands = view.menuCommandsForLongPress?(Position(col: 10, row: 0)) ?? []
            XCTAssertEqual(commands.first?.propertyList as? String, expected, upper + " / " + lower)
        }
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 80, rows: 4)
        view.feed(text: String(repeating: "x", count: 25) + "|right\r\nhttps://evil.example/a   |right\r\n")
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 1)).first?.propertyList as? String,
                       "https://evil.example/a")
    }

    @MainActor
    func testTouchLookupKeepsRealCanvasWrapsAroundLoneDividers() {
        for lead in ["", "│ prior\r\n"] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 27, rows: 4)
            view.feed(text: lead + "│ https://good.example.evilb ")
            let point = Position(col: 10, row: lead.isEmpty ? 0 : 1)
            let expected = "https://good.example.evilb"
            XCTAssertEqual(view.menuCommandsForLongPress?(point).first?.propertyList as? String, expected)
            let bounded = TesseraTerminalLinkMenu.commands(at: point, in: view,
                panes: [.init(x: 1, y: 0, columns: 26, rows: 4)]).first?.propertyList as? String
            XCTAssertTrue(bounded == nil || bounded == expected, "a known pane must not shorten a real canvas wrap")
        }
        let padded = TesseraTerminalContainer(frame: .zero).terminalView
        padded.resize(cols: 27, rows: 4)
        padded.feed(text: "│ https://example.com/a    next")
        XCTAssertEqual(TesseraTerminalLinkMenu.commands(at: Position(col: 10, row: 0), in: padded,
            panes: [.init(x: 1, y: 0, columns: 26, rows: 4)]).first?.propertyList as? String, "https://example.com/a")
        let edge = TesseraTerminalContainer(frame: .zero).terminalView
        edge.resize(cols: 27, rows: 4)
        edge.feed(text: "│ https://example.com/aaaaa next")
        XCTAssertEqual(TesseraTerminalLinkMenu.commands(at: Position(col: 10, row: 0), in: edge,
            panes: [.init(x: 1, y: 0, columns: 26, rows: 4)]).first?.propertyList as? String, "https://example.com/aaaaa")
        let neighbour = TesseraTerminalContainer(frame: .zero).terminalView
        neighbour.resize(cols: 80, rows: 4)
        neighbour.feed(text: "ordinary" + String(repeating: " ", count: 17) + "│" + String(repeating: "x", count: 54)
            + "https://example.com/a" + String(repeating: " ", count: 4) + "│right")
        XCTAssertEqual(TesseraTerminalLinkMenu.commands(at: Position(col: 10, row: 1), in: neighbour,
            panes: [.init(x: 0, y: 0, columns: 25, rows: 4)]).first?.propertyList as? String, "https://example.com/a")
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 27, rows: 4)
        view.feed(text: "x│https://good.example/aaaay│https://example.com/a ")
        XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 1)).first?.propertyList as? String,
                       "https://example.com/a")
    }

    @MainActor
    func testTouchLookupCountsCornersAndArrowsAsContinuingBorders() {
        let corners = (0x250C...0x251B).map { String(Unicode.Scalar($0)!) }
            + (0x2552...0x255D).map { String(Unicode.Scalar($0)!) }
            + (0x256D...0x2570).map { String(Unicode.Scalar($0)!) }
        let pairs = corners.map { ($0, "│") } + ["←", "→", "↑", "↓"].map { ("│", $0) }
        for (upper, lower) in pairs {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "https://good.example.evil" + upper + "right\r\n.example/a" + String(repeating: " ", count: 15) + lower + "right")
            XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 10, row: 0)) ?? []).isEmpty, upper + lower)
        }
    }

    @MainActor
    func testTouchLookupKeepsBothRowsOfUnpaddedTables() {
        for indent in ["", "  "] {
            for border in ["|", "│"] {
                let view = TesseraTerminalContainer(frame: .zero).terminalView
                view.resize(cols: 80, rows: 4)
                view.feed(text: indent + border + "https://example.com/a" + border + "\r\n"
                    + indent + border + "https://example.com/b" + border)
                for row in 0...1 {
                    XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: row)).first?.propertyList as? String,
                                   "https://example.com/" + (row == 0 ? "a" : "b"), indent + border)
                }
            }
        }
    }

    @MainActor
    func testTouchLookupUsesCanvasEdgeBordersButNotNewLinksAsContinuation() {
        let view = TesseraTerminalContainer(frame: .zero).terminalView
        view.resize(cols: 80, rows: 4)
        let edge = "https://example.com/" + String(repeating: "a", count: 59)
        XCTAssertEqual(edge.count, 79)
        view.feed(text: edge + "|\r\n" + "tail" + String(repeating: " ", count: 75) + "|")
        XCTAssertTrue((view.menuCommandsForLongPress?(Position(col: 10, row: 0)) ?? []).isEmpty)
        for lower in ["│not continuation", "https://"] {
            view.feed(text: "\u{1B}[2J\u{1B}[Hhttps://good.example.evil│right\r\n"
                + lower + String(repeating: " ", count: 25 - lower.count) + "│right")
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: 0)).first?.propertyList as? String,
                           "https://good.example.evil", lower)
        }
    }

    @MainActor
    func testTouchLookupHasNoNeighbourOutsideFirstOrLastBufferRow() {
        for row in [0, 3] {
            let view = TesseraTerminalContainer(frame: .zero).terminalView
            view.resize(cols: 80, rows: 4)
            view.feed(text: "\u{1B}[\(row + 1);1Hhttps://example.com/a|jq")
            let terminal = view.getTerminal()
            let snapshot = terminal.linkRowContext(at: .buffer(Position(col: 0, row: row)))
            XCTAssertEqual(snapshot?.rowCount, 4)
            XCTAssertNil(terminal.linkRowContext(at: .buffer(Position(col: 0, row: -1))))
            XCTAssertNil(terminal.linkRowContext(at: .buffer(Position(col: 0, row: 4))))
            XCTAssertEqual(view.menuCommandsForLongPress?(Position(col: 10, row: row)).first?.propertyList as? String,
                           "https://example.com/a")
        }
    }

    @MainActor
    func testTouchLookupDoesNotInventANestedURLFromACroppedBody() {
        for separatesBody in [false, true] {
            let container = TesseraTerminalContainer(frame: .zero)
            let view = container.terminalView
            view.resize(cols: 80, rows: 4)
            view.getTerminal().changeScrollback(200)
            let prefix = "https://good.example/?q=" + String(repeating: "/", count: 6000) + (separatesBody ? " " : "")
            let target = "https://evil.example/a"
            view.feed(text: prefix + target + " ")
            let pressed = prefix.unicodeScalars.count + 5
            let commands = view.menuCommandsForLongPress?(Position(col: pressed % 80, row: pressed / 80)) ?? []
            if separatesBody { XCTAssertEqual(commands.first?.propertyList as? String, target) }
            else { XCTAssertTrue(commands.isEmpty) }
        }
    }

    @MainActor
    func testVisibleMoshReaderOwnsLinkLookupWithoutFallingThroughBlankHistory() {
        let canvas = TesseraTerminalContainer(frame: .zero).terminalView
        let reader = TesseraTerminalContainer(frame: .zero).terminalView
        canvas.resize(cols: 80, rows: 4)
        reader.resize(cols: 80, rows: 4)
        canvas.feed(text: "https://example.com/live")
        reader.feed(text: "http://localhost:3000/history\r\nblank history")
        reader.frame.size = reader.getOptimalFrameSize().size
        let cell = CGSize(width: reader.frame.width / 80, height: reader.frame.height / 4)
        let position = Position(col: 4, row: 0)
        func commands(_ point: CGPoint) -> [UICommand] {
            TesseraTerminalLinkMenu.commands(at: position, in: canvas, reader: reader, readerPoint: point)
        }
        XCTAssertEqual(commands(CGPoint(x: cell.width * 4.5, y: cell.height * 0.5)).first?.propertyList as? String,
                       "http://localhost:3000/history")
        XCTAssertTrue(commands(CGPoint(x: cell.width * 4.5, y: cell.height * 1.5)).isEmpty,
                      "A blank historical cell must not offer the live URL underneath it")
        XCTAssertEqual(commands(CGPoint(x: -1, y: 0)).first?.propertyList as? String, "https://example.com/live")
    }

    @MainActor
    func testCopyCommandCopiesExactTargetWithoutTerminalInput() throws {
        let pasteboard = UIPasteboard.general
        let previousItems = pasteboard.items
        defer { pasteboard.items = previousItems }
        var input: [UInt8] = []
        let coordinator = linkCoordinator(onSend: { input.append(contentsOf: $0) }, onOpenLink: { _ in
            XCTFail("Copy Link must not open anything")
            return true
        })
        let container = TesseraTerminalContainer(frame: .zero)
        container.terminalView.terminalDelegate = coordinator
        let link = "HTTPS://example.com/a%20b?q=one#top"
        let command = try XCTUnwrap(TesseraTerminalLinkMenu.commands(for: link).first { $0.action == #selector(TesseraTerminalContainer.copyTerminalLink(_:)) })
        _ = container.perform(command.action, with: command)
        XCTAssertEqual(pasteboard.string, "https://example.com/a%20b?q=one#top")
        XCTAssertTrue(input.isEmpty)
    }

    @MainActor
    private func linkCoordinator(
        onSend: @escaping (ArraySlice<UInt8>) -> Void,
        onOpenLink: @escaping (String) -> Bool
    ) -> TerminalSurfaceBound.Coordinator {
        TerminalSurfaceBound.Coordinator(
            onReady: {}, onSend: onSend, onResize: { _, _ in }, onTitle: { _ in },
            onUserActivity: nil, onBell: nil, onOpenLink: onOpenLink, onPrimaryScrollbackDelta: nil,
            onPrimaryScrollbackUnderflow: nil, agentScrollBlockingActive: false,
            onAgentScrollBlocked: nil, mouseReportingImpliesAltScreen: false,
            suppressDirectColorQueryResponses: true, softwareModifierState: nil,
            onHardwareKey: nil, onTerminalScrolled: nil, scrollRetentionID: nil, onScrollDiagnostic: nil)
    }
}
