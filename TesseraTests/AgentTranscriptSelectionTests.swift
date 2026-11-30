import ObjectiveC
import UIKit
import SwiftUI
import TesseraCore
import XCTest
@testable import Tessera

/// Selection + thread → menu items. Pure: no UIKit, no session.
final class AgentTranscriptSelectionPolicyTests: XCTestCase {
    private let hostID = UUID()
    private let sessionID = UUID()

    private func thread(
        bound: Bool = true, connected: Bool = true, directory: String? = "/srv/app", opener: Bool = true
    ) -> AgentTranscriptSelectionThread {
        AgentTranscriptSelectionThread(
            hostID: hostID, boundSessionID: bound ? sessionID : nil,
            sessionConnected: bound && connected, directory: directory, canOpenArtifacts: opener)
    }

    // Written before the fix: parse() drops file destinations, the renderer
    // filters them again, and the transcript URL handler never runs a path action.
    func testFileLinkDestinationNormalizationMatchesAndroid() {
        let cases = [
            "/srv/report.md": "/srv/report.md",
            "~/notes.md:12": "~/notes.md",
            "~/x": "~/x",
            "file:///srv/my%20report%2Bv1.md:12:3": "/srv/my report+v1.md",
            "file://localhost/srv/report.md#L2": "/srv/report.md",
            "docs/report.md#L12": "docs/report.md",
            "../report.md#L12-L30": "../report.md",
            "README.md:12:3": "README.md",
            "README.md:12#L3": "README.md",
            "LICENSE": "LICENSE",
            "/srv/a+b%2520.md": "/srv/a+b%20.md",
            "/srv/x%3A12%23L3": "/srv/x:12#L3",
            "file:///srv/report%23L12": "/srv/report#L12",
            "file:///srv/report%3A12": "/srv/report:12",
            "docs/report.md#intro": "docs/report.md",
            "docs/report.md?mode=raw#intro": "docs/report.md",
            "docs/report.md:12:3?mode=raw#L4": "docs/report.md",
            "file:///srv/report.md:12?mode=raw#intro": "/srv/report.md",
            "file:///srv/a+b.md": "/srv/a+b.md",
            "docs/my report.md": "docs/my report.md",
            "docs/my%20report.md": "docs/my report.md",
            "docs/report%3Fraw%23intro": "docs/report?raw#intro",
            "/srv/report.md.": "/srv/report.md.",
            "/srv/report.md%20": "/srv/report.md ",
            "/srv/%FF.md": "/srv/�.md",
        ]
        for (destination, expected) in cases {
            XCTAssertEqual(AgentTranscriptLinkDestination.path(destination), expected, destination)
            let url = AgentTranscriptLinkDestination.url(destination)
            XCTAssertNotNil(url, destination)
            XCTAssertEqual(url.flatMap(AgentTranscriptLinkDestination.filePath), expected, destination)
        }
        for destination in [
            "",
            "https://example.com/a:12#L9",
            "http://localhost:8000/a",
            "mailto:a@b.com",
            "tel:123",
            "ssh://host/a",
            "#section",
            "?query",
            "file://other-host/a",
            "file:///bad%ZZ",
            "file://user@localhost/a",
            "file:relative",
            "file:///a[b]",
            "file:///a\\b",
            "file:///a#bad\u{0001}fragment",
            "file:///a#b#c",
            "/bad%00path",
            "/bad%7Fpath",
            "/bad%C2%85path",
            String(repeating: "a", count: 4097)
        ] {
            XCTAssertNil(AgentTranscriptLinkDestination.path(destination), destination)
        }
    }

    func testExactPathExpansionPreservesDecodedWhitespaceAndOnlyNormalizesSegments() {
        XCTAssertEqual(RemotePathResolver.expandExactPath("/srv/report.md ", home: nil, cwd: nil), "/srv/report.md ")
        XCTAssertEqual(RemotePathResolver.expandExactPath("../ report.md ", home: nil, cwd: "/srv/app"), "/srv/ report.md ")
        XCTAssertEqual(RemotePathResolver.expandExactPath("~/x/../ report.md ", home: "/home/mock", cwd: nil), "/home/mock/ report.md ")
        XCTAssertEqual(RemotePathResolver.expandExactPath("~", home: "/", cwd: nil), "/")
        XCTAssertNil(RemotePathResolver.expandExactPath("~/x", home: nil, cwd: "/srv"))
        XCTAssertNil(RemotePathResolver.expandExactPath("~other/x", home: "/home/mock", cwd: nil))
        XCTAssertNil(RemotePathResolver.expandExactPath("x", home: nil, cwd: nil))
        XCTAssertNil(RemotePathResolver.expandExactPath("", home: nil, cwd: "/srv"))
        XCTAssertNil(RemotePathResolver.expandExactPath("/srv/bad\u{0000}path", home: nil, cwd: nil))
    }

    func testTranscriptMarkdownPreservesOnlyActionableLinkDestinations() {
        let document = AgentTranscriptMarkdown.parse("[test report](/srv/report.md:12) [relative](LICENSE) [call](tel:123) [bad](javascript:alert) plain /srv/unlinked.md `docs/code.md`")
        func links(_ nodes: [AgentMarkdownNode]) -> [URL] {
            nodes.flatMap { node -> [URL] in
                (node.kind == .link ? [AgentTranscriptLinkDestination.url(node.destination)].compactMap { $0 } : []) + links(node.children)
            }
        }
        let urls = links(document.blocks)
        XCTAssertEqual(urls.count, 3)
        XCTAssertEqual(urls.compactMap(AgentTranscriptLinkDestination.filePath), ["/srv/report.md", "LICENSE"])
        XCTAssertEqual(urls.last?.scheme, "tel")
        for destination in ["https://example.com/a", "http://localhost:8000/a", "mailto:a@b.com", "tel:123"] {
            XCTAssertEqual(AgentTranscriptLinkDestination.url(destination)?.absoluteString, destination)
        }
        XCTAssertNil(AgentTranscriptLinkDestination.url("javascript:alert"))
    }

    func testRemoteLoopbackLinkOffersOnlyOpenInArtifacts() {
        for link in ["http://localhost:8001/laptop.html", "  https://127.0.0.1:8443/app?x=1\n", "http://[::1]:3000"] {
            XCTAssertEqual(AgentTranscriptSelectionPolicy.kind(of: link), .link, link)
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: link, thread: thread()), [.openInArtifacts], link)
            // No Reveal for links, bound or not, connected or not.
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: link, thread: thread(bound: false)), [.openInArtifacts])
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: link, thread: thread(connected: false)), [.openInArtifacts])
        }
    }

    func testLinkWithoutAnOpenerOffersNothing() {
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(
            for: "http://localhost:8001/", thread: thread(opener: false)), [])
    }

    func testNonLoopbackLinksKeepSafariWithAndWithoutAnArtifactsOpener() {
        for host in ["example.com", "localhost.example.com", "127.example", "[::2]", "10.0.0.1"] {
            let link = "https://\(host)/"
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: link, thread: thread()), [.openInArtifacts, .openInSafari], link)
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: link, thread: thread(opener: false)), [.openInSafari], link)
        }
    }

    func testOtherLinksAreNeitherLinksNorPaths() {
        for text in ["file:///etc/hosts", "ssh://user@host/srv/app", "ftp://mirror/pub/x.tar.gz"] {
            XCTAssertEqual(AgentTranscriptSelectionPolicy.kind(of: text), .other, text)
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: text, thread: thread()), [], text)
        }
    }

    func testAbsoluteTildeAndRelativePathsOfferBothOnAConnectedBoundThread() {
        for path in ["/etc/hosts", "~/atlas/README.md", "README.md", "src/app/main.swift", "'docs/my notes.md'",
                     "Sources/App.swift:23:5", "docs/review\n    v3.pdf"] {
            XCTAssertEqual(AgentTranscriptSelectionPolicy.kind(of: path), .path, path)
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: path, thread: thread()),
                           [.openInArtifacts, .revealInFiles], path)
            // The directory only matters when the action runs.
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: path, thread: thread(directory: nil)),
                           [.openInArtifacts, .revealInFiles], path)
        }
    }

    func testPlainProseOffersNothing() {
        for text in ["hello", "The notes are in the usual place", "  ", "", "v3", "Done."] {
            XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: text, thread: thread()), [], text)
        }
        // Over the length cap nothing is classified at all.
        let long = "/" + String(repeating: "a", count: AgentTranscriptSelectionPolicy.maximumSelectionUTF8)
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: long, thread: thread()), [])
    }

    func testUnboundThreadHidesRevealButKeepsOpen() {
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: "/etc/hosts", thread: thread(bound: false)),
                       [.openInArtifacts])
        XCTAssertNil(thread(bound: false).revealSessionID)
    }

    func testDisconnectedSessionHidesRevealButKeepsOpen() {
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: "/etc/hosts", thread: thread(connected: false)),
                       [.openInArtifacts])
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: "~/x.md", thread: thread(connected: false)),
                       [.openInArtifacts])
        XCTAssertNil(thread(connected: false).revealSessionID)
    }

    func testNoOpenerLeavesOnlyRevealAndNoThreadLeavesNothing() {
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: "/etc/hosts", thread: thread(opener: false)),
                       [.revealInFiles])
        XCTAssertEqual(AgentTranscriptSelectionPolicy.items(for: "/etc/hosts", thread: nil), [])
    }

    func testTitlesAreTheTerminalsOwnStrings() {
        XCTAssertEqual(AgentTranscriptSelectionItem.openInArtifacts.title, String(localized: "Open in Artifacts"))
        XCTAssertEqual(AgentTranscriptSelectionItem.revealInFiles.title, String(localized: "Reveal in Files"))
    }
}

/// The actions, against a mock Files bridge. Nothing here may connect a
/// session; the only connect is the bound, connected session's bridge.
@MainActor
final class AgentTranscriptSelectionPerformerTests: XCTestCase {
    private let hostID = UUID()
    private let sessionID = UUID()
    private var opened: [ArtifactOpenRequest] = []
    private var revealed: [(UUID, String)] = []
    private var reports: [String] = []
    private var bridgeRequests = 0
    private var cleared = 0

    override func setUp() {
        super.setUp()
        opened = []; revealed = []; reports = []; bridgeRequests = 0; cleared = 0
    }

    private func makeBridge() -> MockFileBridge {
        let notes = RemoteFileEntry(name: "README.md", path: "/home/mock/atlas/README.md", kind: .file,
                                    size: 3, modified: nil, permissions: 0o644)
        let atlas = RemoteFileEntry(name: "atlas", path: "/home/mock/atlas", kind: .directory,
                                    size: nil, modified: nil, permissions: 0o755)
        let main = RemoteFileEntry(name: "main.swift", path: "/srv/app/main.swift", kind: .file,
                                   size: 3, modified: nil, permissions: 0o644)
        return MockFileBridge(
            key: FileBridgeKey(hostID: hostID, user: "mock", address: "mock.local", port: 22),
            tree: ["/home/mock": [atlas], "/home/mock/atlas": [notes], "/srv/app": [main], "/srv": [], "/": []])
    }

    private func performer(
        bound: Bool = true, connected: Bool = true, directory: String? = "/srv/app",
        bridge: MockFileBridge? = nil, opener: Bool = true
    ) -> AgentTranscriptSelectionPerformer {
        let bridge = bridge ?? makeBridge()
        let state = AgentTranscriptSelectionThread(
            hostID: hostID, boundSessionID: bound ? sessionID : nil,
            sessionConnected: bound && connected, directory: directory, canOpenArtifacts: opener)
        return AgentTranscriptSelectionPerformer(
            thread: { state },
            openArtifact: opener ? { [unowned self] in opened.append($0) } : nil,
            bridge: { [unowned self] id in
                bridgeRequests += 1
                XCTAssertEqual(id, sessionID)
                return bridge
            },
            reveal: { [unowned self] in revealed.append(($0, $1)) },
            report: { [unowned self] in reports.append($0) },
            clearSelection: { [unowned self] in
                // The action lands first; clearing comes after it.
                XCTAssertEqual(opened.count + revealed.count, cleared + 1)
                cleared += 1
            }
        )
    }

    // Regression: link taps used pathCandidates, which removes punctuation,
    // and resolve(anyOf:), whose fallback can open a whitespace-collapsed sibling.
    func testFileLinksPreservePunctuationAndNeverGuessWhitespaceSiblings() async {
        let paths = ["/srv/report.md.", "/srv/report.md,", "/srv/report.md;", "/srv/report.md:"]
        let entries = (paths + ["/srv/report.md", "/srv/myreport.md"]).map {
            RemoteFileEntry(name: ($0 as NSString).lastPathComponent, path: $0, kind: .file,
                            size: 3, modified: nil, permissions: 0o644)
        }
        let bridge = MockFileBridge(
            key: FileBridgeKey(hostID: hostID, user: "mock", address: "mock.local", port: 22),
            tree: ["/srv": entries, "/": []])
        for path in paths { _ = await performer(bridge: bridge).openLinkPath(path) }
        XCTAssertEqual(opened.map(\.target), paths.map { .file(path: $0) })
        _ = await performer(bridge: bridge).openLinkPath("/srv/my report.md")
        XCTAssertEqual(opened.count, paths.count)
        XCTAssertEqual(reports, [String(localized: "Not found: \("/srv/my report.md")")])
        // Selected prose retains punctuation cleanup and tolerant resolution.
        await performer(bridge: bridge).perform(.openInArtifacts, selection: "\"/srv/my report.md\"")
        XCTAssertEqual(opened.last?.target, .file(path: "/srv/myreport.md"))
        await performer(bridge: bridge).perform(.openInArtifacts, selection: "/srv/report.md.")
        XCTAssertEqual(opened.last?.target, .file(path: "/srv/report.md"))
    }

    func testEncodedFilenameCharactersSurviveExactRouting() async {
        let path = "/srv/ report:12#L3 "
        let entry = RemoteFileEntry(name: " report:12#L3 ", path: path, kind: .file,
                                    size: 3, modified: nil, permissions: 0o644)
        let bridge = MockFileBridge(
            key: FileBridgeKey(hostID: hostID, user: "mock", address: "mock.local", port: 22),
            tree: ["/srv": [entry]])
        let destination = "file:///srv/%20report%3A12%23L3%20?raw=1#intro"
        _ = await performer(bridge: bridge).openLinkPath(destination)
        _ = await performer(connected: false).openLinkPath(destination)
        XCTAssertEqual(opened.map(\.target), [.file(path: path), .file(path: path)])
        XCTAssertTrue(reports.isEmpty)
    }

    func testOfflineFileLinksPreservePunctuationWithoutRequestingFiles() async {
        for path in ["/srv/report.md.", "/srv/report.md,", "/srv/report.md;", "/srv/report.md:"] {
            _ = await performer(connected: false).openLinkPath(path)
            XCTAssertEqual(opened.last?.target, .file(path: path))
        }
        XCTAssertEqual(bridgeRequests, 0)
        XCTAssertTrue(reports.isEmpty)
    }

    func testFileLinkTapUsesSelectionOpenerAndHostFallbackAndDirectoryMiss() async throws {
        let live = performer()
        let absoluteHandled = await live.openLinkPath("/srv/app/main.swift:12:3")
        XCTAssertTrue(absoluteHandled)
        let homeHandled = await live.openLinkPath("~/atlas/README.md#L1-L20")
        XCTAssertTrue(homeHandled)
        let relativeHandled = await live.openLinkPath("main.swift#L2")
        XCTAssertTrue(relativeHandled)
        XCTAssertEqual(opened.map(\.target), [.file(path: "/srv/app/main.swift"),
                                               .file(path: "/home/mock/atlas/README.md"), .file(path: "/srv/app/main.swift")])
        let fileURLHandled = await performer(connected: false).openLinkPath("file:///srv/my%20report%2Bv1.md:2:4")
        XCTAssertTrue(fileURLHandled)
        let unboundHandled = await performer(bound: false).openLinkPath("../report.md")
        XCTAssertTrue(unboundHandled)
        XCTAssertEqual(opened.suffix(2).map(\.target), [.file(path: "/srv/my report+v1.md"), .file(path: "/srv/report.md")])
        XCTAssertNil(opened.last?.sessionID)
        let extensionlessHandled = await performer(bound: false).openLinkPath("LICENSE")
        XCTAssertTrue(extensionlessHandled)
        XCTAssertEqual(opened.last?.target, .file(path: "/srv/app/LICENSE"))
        let requests = bridgeRequests
        let missingDirectoryHandled = await performer(directory: nil).openLinkPath("docs/report.md")
        XCTAssertTrue(missingDirectoryHandled)
        XCTAssertEqual(bridgeRequests, requests, "unknown relative paths miss before Files work")
        XCTAssertEqual(reports, [RemotePathResolver.noDirectorySignalMessage(for: "docs/report.md")])
        let webHandled = await live.openLinkPath("https://example.com")
        XCTAssertFalse(webHandled)
        XCTAssertEqual(opened.count, 6)
        XCTAssertTrue(opened.allSatisfy { $0.origin == .terminalSelection })
    }

    func testRenderedFileLinkTapAndContextMenuReachSameScopedOpener() async throws {
        let transcript = UIScrollView(), text = UITextView()
        transcript.addSubview(text)
        let threadID = AgentThreadID(hostID: hostID, providerID: .codex, providerSessionID: "file-links")!
        let context = AgentTranscriptSelectionContext()
        context.threadID = threadID
        let action = performer(connected: false)
        context.thread = action.thread
        let openedLink = expectation(description: "scoped path opener")
        openedLink.expectedFulfillmentCount = 2
        context.openLinkPath = { destination in
            Task { _ = await action.openLinkPath(destination); openedLink.fulfill() }
        }
        AgentTranscriptSelectionRegistry.register(context, for: transcript)
        defer { AgentTranscriptSelectionRegistry.unregister(context, from: transcript) }
        let url = try XCTUnwrap(AgentTranscriptLinkDestination.url("file:///srv/report%23L12.#intro"))
        let coordinator = AgentTranscriptFileLinkText.Coordinator()
        coordinator.openURL = { url in
            XCTAssertTrue(AgentTranscriptSelectionRegistry.openLinkPath(url, threadID: threadID))
        }
        let tap = UIButton()
        tap.addAction(coordinator.linkAction(for: url), for: .touchUpInside)
        withExtendedLifetime(coordinator) { tap.sendActions(for: .touchUpInside) }
        let menu = try XCTUnwrap(AgentTranscriptFileLinkMenu.menu(for: url, in: text))
        let item = try XCTUnwrap(menu.children.first as? UIAction)
        XCTAssertEqual(item.title, AgentTranscriptSelectionItem.openInArtifacts.title)
        let menuButton = UIButton()
        menuButton.addAction(item, for: .touchUpInside)
        menuButton.sendActions(for: .touchUpInside)
        await fulfillment(of: [openedLink], timeout: 2)
        XCTAssertEqual(opened.map(\.target), [.file(path: "/srv/report#L12."), .file(path: "/srv/report#L12.")])
        XCTAssertEqual(bridgeRequests, 0)
        XCTAssertNil(AgentTranscriptFileLinkMenu.menu(for: URL(string: "https://example.com")!, in: text))
    }

    // Adversarial review: UIKit originally baked in T.fg and left native
    // table paragraphs at their default alignment, ignoring SwiftUI modifiers.
    func testFileLinkedNativeTextKeepsQuoteColorAndTableAlignment() {
        let content = AttributedString("report")
        let rendered = AgentTranscriptFileLinkText.attributedText(
            content, size: 14, textStyle: .body, semibold: false, isPhone: false,
            foreground: .secondaryLabel, alignment: .right, traits: UITraitCollection(preferredContentSizeCategory: .large))
        XCTAssertEqual(rendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .secondaryLabel)
        XCTAssertEqual((rendered.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .right)
    }

    func testLinkOpensTheTerminalsPageRequestWithTheBoundSession() async {
        await performer().perform(.openInArtifacts, selection: " http://localhost:8001/laptop.html\n")
        XCTAssertEqual(opened, [ArtifactTerminalLinkRouting.request(
            for: "http://localhost:8001/laptop.html", hostID: hostID, sessionID: sessionID, canOpenArtifact: true)!])
        XCTAssertEqual(opened.first?.origin, .terminalLink)
        XCTAssertEqual(bridgeRequests, 0)
        XCTAssertEqual(cleared, 1)
        XCTAssertTrue(reports.isEmpty)
    }

    func testLinkOnAnUnboundOrDisconnectedThreadStillOpensWithoutAnyBridge() async {
        await performer(bound: false).perform(.openInArtifacts, selection: "http://localhost:8001/")
        await performer(connected: false).perform(.openInArtifacts, selection: "http://localhost:8001/")
        XCTAssertEqual(opened.map(\.target), [.page(scheme: "http", port: 8001, path: "/"),
                                              .page(scheme: "http", port: 8001, path: "/")])
        XCTAssertEqual(opened.map(\.sessionID), [nil, sessionID])
        XCTAssertEqual(bridgeRequests, 0)
    }

    func testAbsolutePathOpensTheResolvedFileOnTheThreadsHost() async {
        let bridge = makeBridge()
        await performer(bridge: bridge).perform(.openInArtifacts, selection: "/srv/app/main.swift")
        XCTAssertEqual(opened, [ArtifactOpenRequest(
            hostID: hostID, target: .file(path: "/srv/app/main.swift"), origin: .terminalSelection, sessionID: sessionID)])
        XCTAssertEqual(bridge.state, .connected)
        XCTAssertTrue(reports.isEmpty)
    }

    func testTildePathExpandsAgainstTheBridgesHome() async {
        await performer().perform(.openInArtifacts, selection: "~/atlas/README.md")
        XCTAssertEqual(opened.map(\.target), [.file(path: "/home/mock/atlas/README.md")])
    }

    func testRelativePathResolvesAgainstTheBoundPanesDirectory() async {
        await performer(directory: "/srv/app").perform(.openInArtifacts, selection: "main.swift")
        XCTAssertEqual(opened.map(\.target), [.file(path: "/srv/app/main.swift")])
    }

    func testRelativePathWithoutADirectoryIsTheTerminalsMiss() async {
        await performer(directory: nil).perform(.openInArtifacts, selection: "main.swift")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(reports, [RemotePathResolver.noDirectorySignalMessage(for: "main.swift")])
        XCTAssertEqual(reports.first, String(localized: "Can't resolve \("main.swift") — no directory signal for relative paths."))
    }

    func testRevealOpensTheFilesParentAndADirectoryOpensItself() async {
        await performer().perform(.revealInFiles, selection: "~/atlas/README.md")
        await performer().perform(.openInArtifacts, selection: "~/atlas")
        await performer().perform(.revealInFiles, selection: "/home/mock/atlas")
        XCTAssertEqual(revealed.map { $0.0 }, [sessionID, sessionID, sessionID])
        XCTAssertEqual(revealed.map { $0.1 }, ["/home/mock/atlas", "/home/mock/atlas", "/home/mock/atlas"])
        XCTAssertTrue(opened.isEmpty)
    }

    func testMissesMatchTheTerminalsMessages() async throws {
        await performer().perform(.openInArtifacts, selection: "/srv/app/missing.swift")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(reports.count, 1)

        // The terminal's selection menu over the same bridge and selection.
        let controller = FilesPanelController()
        controller.attach(bridge: makeBridge())
        var terminalMisses: [String] = []
        controller.openTerminalPath("/srv/app/missing.swift", cwd: nil, intent: .openInArtifacts,
                                    openInArtifacts: { _ in XCTFail("opened a missing file") }) { terminalMisses.append($0) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while terminalMisses.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(terminalMisses, reports)
    }

    func testDisconnectedAbsolutePathOpensTheHostTabWithoutTouchingFiles() async {
        await performer(connected: false).perform(.openInArtifacts, selection: "/srv/app/../app/main.swift")
        XCTAssertEqual(opened, [ArtifactOpenRequest(
            hostID: hostID, target: .file(path: "/srv/app/main.swift"), origin: .terminalSelection, sessionID: sessionID)])
        XCTAssertEqual(bridgeRequests, 0)
    }

    func testUnboundAbsolutePathOpensWithoutASessionHint() async {
        await performer(bound: false).perform(.openInArtifacts, selection: "/etc/hosts")
        XCTAssertEqual(opened.map(\.sessionID), [nil])
        XCTAssertEqual(opened.map(\.target), [.file(path: "/etc/hosts")])
        XCTAssertEqual(bridgeRequests, 0)
    }

    func testDisconnectedTildeAndRelativePathsAreMissesThatNeverConnect() async {
        await performer(connected: false).perform(.openInArtifacts, selection: "~/atlas/README.md")
        await performer(connected: false, directory: nil).perform(.openInArtifacts, selection: "README.md")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(reports, [String(localized: "Not connected to the host."),
                                 RemotePathResolver.noDirectorySignalMessage(for: "README.md")])
        XCTAssertEqual(bridgeRequests, 0)
    }

    func testRevealAfterTheSessionDroppedIsAMissNotAConnect() async {
        await performer(connected: false).perform(.revealInFiles, selection: "/etc/hosts")
        await performer(bound: false).perform(.revealInFiles, selection: "/etc/hosts")
        XCTAssertTrue(revealed.isEmpty)
        XCTAssertEqual(reports, Array(repeating: String(localized: "Not connected to the host."), count: 2))
        XCTAssertEqual(bridgeRequests, 0)
    }

    func testProseDoesNothing() async {
        await performer().perform(.openInArtifacts, selection: "just some words")
        await performer().perform(.revealInFiles, selection: "https://example.com/a/b")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(revealed.isEmpty)
        XCTAssertTrue(reports.isEmpty)
        XCTAssertEqual(bridgeRequests, 0)
    }
}

/// The UIKit side: install decision, transcript scoping, selected text.
@MainActor
final class AgentTranscriptEditMenuHookTests: XCTestCase {
    func testInstallsOnlyWhereUIWindowInheritsTheResponderImplementation() {
        XCTAssertEqual(AgentTranscriptEditMenuHook.installDecision(windowHasOwnImplementation: false), .install)
        XCTAssertEqual(AgentTranscriptEditMenuHook.installDecision(windowHasOwnImplementation: true), .refuse)
    }

    func testInstallAddsAWindowImplementationOnceAndLeavesUIResponderAlone() {
        let selector = #selector(UIResponder.buildMenu(with:))
        let responderIMP = method_getImplementation(class_getInstanceMethod(UIResponder.self, selector)!)
        AgentTranscriptEditMenuHook.installIfNeeded()
        AgentTranscriptEditMenuHook.installIfNeeded()
        XCTAssertTrue(AgentTranscriptEditMenuHook.isInstalled)
        let windowIMP = method_getImplementation(class_getInstanceMethod(UIWindow.self, selector)!)
        XCTAssertNotEqual(windowIMP, responderIMP)
        XCTAssertEqual(method_getImplementation(class_getInstanceMethod(UIResponder.self, selector)!), responderIMP)
        XCTAssertEqual(method_getImplementation(class_getInstanceMethod(UIView.self, selector)!), responderIMP)
    }

    func testScopeWalksPastInnerScrollViewsToTheMarkedTranscript() {
        let transcript = UIScrollView()
        let row = UIView()
        let codeBlock = UIScrollView()
        let text = UILabel()
        transcript.addSubview(row); row.addSubview(codeBlock); codeBlock.addSubview(text)
        let context = AgentTranscriptSelectionContext()

        XCTAssertNil(AgentTranscriptSelectionRegistry.context(enclosing: text))
        AgentTranscriptSelectionRegistry.register(context, for: transcript)
        XCTAssertTrue(AgentTranscriptSelectionRegistry.hasTranscripts)
        XCTAssertTrue(AgentTranscriptSelectionRegistry.context(enclosing: text) === context)
        XCTAssertTrue(AgentTranscriptSelectionRegistry.context(enclosing: codeBlock) === context)
        XCTAssertNil(AgentTranscriptSelectionRegistry.context(enclosing: UILabel()))

        AgentTranscriptSelectionRegistry.unregister(AgentTranscriptSelectionContext(), from: transcript)
        XCTAssertTrue(AgentTranscriptSelectionRegistry.context(enclosing: text) === context, "a stranger can't unregister")
        AgentTranscriptSelectionRegistry.unregister(context, from: transcript)
        XCTAssertNil(AgentTranscriptSelectionRegistry.context(enclosing: text))
    }

    func testRegistryHoldsNeitherTheViewNorTheContext() {
        weak var weakContext: AgentTranscriptSelectionContext?
        weak var weakScroll: UIScrollView?
        let child = UIView()
        autoreleasepool {
            let scroll = UIScrollView()
            let context = AgentTranscriptSelectionContext()
            weakContext = context; weakScroll = scroll
            AgentTranscriptSelectionRegistry.register(context, for: scroll)
            scroll.addSubview(child)
            XCTAssertNotNil(AgentTranscriptSelectionRegistry.context(enclosing: child))
            child.removeFromSuperview()
        }
        XCTAssertNil(weakContext)
        XCTAssertNil(weakScroll)
    }

    func testSelectedTextReadsOnlyReadOnlySelections() {
        let readOnly = UITextView()
        readOnly.isEditable = false
        readOnly.text = "open ~/atlas/README.md now"
        readOnly.selectedRange = NSRange(location: 5, length: 17)
        XCTAssertEqual(AgentTranscriptEditMenuHook.selectedText(of: readOnly), "~/atlas/README.md")

        readOnly.selectedRange = NSRange(location: 5, length: 0)
        XCTAssertNil(AgentTranscriptEditMenuHook.selectedText(of: readOnly))

        let editable = UITextView()
        editable.text = "~/atlas/README.md"
        editable.selectedRange = NSRange(location: 0, length: 17)
        XCTAssertNil(AgentTranscriptEditMenuHook.selectedText(of: editable), "the composer keeps its own menu")

        let field = UITextField()
        field.text = "~/atlas/README.md"
        XCTAssertNil(AgentTranscriptEditMenuHook.selectedText(of: field))
        XCTAssertNil(AgentTranscriptEditMenuHook.selectedText(of: UIView()))
    }
}

/// A tap or click outside a transcript selection clears it (device report
/// 2026-11-29: the highlight stayed wherever the reader tapped). A native
/// read-only text view stands in for SwiftUI's selection view: both are the
/// first responder `UITextInput` the clearer acts on.
@MainActor
final class AgentTranscriptSelectionClearingTests: XCTestCase {
    private struct Transcript {
        let window: UIWindow
        let scroll: UIScrollView
        let text: UITextView
        let context: AgentTranscriptSelectionContext
    }

    private func makeTranscript(editable: Bool = false) throws -> Transcript {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let root = UIViewController()
        window.rootViewController = root
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        root.view.addSubview(scroll)
        let text = UITextView(frame: CGRect(x: 20, y: 20, width: 460, height: 60))
        text.isEditable = editable
        text.isSelectable = true
        text.isScrollEnabled = false
        text.text = "Alpha paragraph holds several plain words to select."
        scroll.addSubview(text)
        window.makeKeyAndVisible()
        let context = AgentTranscriptSelectionContext()
        AgentTranscriptSelectionRegistry.register(context, for: scroll)
        addTeardownBlock { @MainActor in
            AgentTranscriptSelectionRegistry.unregister(context, from: scroll)
            text.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        return Transcript(window: window, scroll: scroll, text: text, context: context)
    }

    /// Selects "several" and returns its highlight in window coordinates.
    private func selectWord(in transcript: Transcript) throws -> CGRect {
        let text = transcript.text
        XCTAssertTrue(text.becomeFirstResponder(), "a selectable text view takes the selection")
        text.selectedRange = NSRange(location: 22, length: 7)
        XCTAssertEqual(AgentTranscriptEditMenuHook.selectedText(of: text), "several")
        let range = try XCTUnwrap(text.selectedTextRange)
        let rect = text.selectionRects(for: range).map(\.rect).reduce(CGRect.null) { $0.union($1) }
        XCTAssertFalse(rect.isNull)
        return text.convert(rect, to: transcript.window)
    }

    private func isCleared(_ text: UITextView) -> Bool {
        AgentTranscriptEditMenuHook.selectedText(of: text) == nil && !text.isFirstResponder
    }

    func testATapOnBlankTranscriptClearsTheSelection() throws {
        let transcript = try makeTranscript()
        _ = try selectWord(in: transcript)
        XCTAssertTrue(AgentTranscriptSelectionClearing.clear(in: transcript.window, unlessAt: CGPoint(x: 300, y: 300)))
        XCTAssertTrue(isCleared(transcript.text))
    }

    func testATapOnAnotherWordOfTheSameTextClearsTheSelection() throws {
        let transcript = try makeTranscript()
        let highlight = try selectWord(in: transcript)
        let alpha = CGPoint(x: transcript.text.convert(CGPoint.zero, to: transcript.window).x + 8, y: highlight.midY)
        XCTAssertLessThan(alpha.x, highlight.minX - 6, "the point is on \"Alpha\", left of the highlight")
        XCTAssertTrue(AgentTranscriptSelectionClearing.clear(in: transcript.window, unlessAt: alpha))
        XCTAssertTrue(isCleared(transcript.text))
    }

    func testATapOnTheHighlightLeavesItToTheSystemMenu() throws {
        let transcript = try makeTranscript()
        let highlight = try selectWord(in: transcript)
        XCTAssertFalse(AgentTranscriptSelectionClearing.clear(
            in: transcript.window, unlessAt: CGPoint(x: highlight.midX, y: highlight.midY)))
        XCTAssertEqual(AgentTranscriptEditMenuHook.selectedText(of: transcript.text), "several")
        XCTAssertTrue(transcript.text.isFirstResponder)
    }

    func testTextOutsideATranscriptKeepsItsSelection() throws {
        let transcript = try makeTranscript()
        _ = try selectWord(in: transcript)
        AgentTranscriptSelectionRegistry.unregister(transcript.context, from: transcript.scroll)
        XCTAssertFalse(AgentTranscriptSelectionClearing.clear(in: transcript.window, unlessAt: CGPoint(x: 300, y: 300)))
        XCTAssertEqual(AgentTranscriptEditMenuHook.selectedText(of: transcript.text), "several")
    }

    func testEditableTextKeepsItsSelection() throws {
        let transcript = try makeTranscript(editable: true)
        let text = transcript.text
        XCTAssertTrue(text.becomeFirstResponder())
        text.selectedRange = NSRange(location: 22, length: 7)
        XCTAssertFalse(AgentTranscriptSelectionClearing.clear(in: transcript.window, unlessAt: CGPoint(x: 300, y: 300)),
                       "a composer inside a transcript keeps its own selection")
        XCTAssertEqual(text.selectedRange, NSRange(location: 22, length: 7))
    }

    func testOneClearerPerWindowThatWaitsForADoubleTap() throws {
        let transcript = try makeTranscript()
        AgentTranscriptSelectionClearing.install(in: transcript.window)
        AgentTranscriptSelectionClearing.install(in: transcript.window)
        let recognizers = transcript.window.gestureRecognizers ?? []
        let clearers = recognizers.compactMap { $0 as? AgentTranscriptSelectionClearer }
        let doubleTaps = recognizers.compactMap { $0 as? AgentTranscriptDoubleTapObserver }
        XCTAssertEqual(clearers.count, 1)
        XCTAssertEqual(doubleTaps.count, 1)
        XCTAssertEqual(doubleTaps.first?.numberOfTapsRequired, 2)
        for recognizer in clearers as [UIGestureRecognizer] + doubleTaps {
            XCTAssertFalse(recognizer.cancelsTouchesInView, "the observers never take a touch")
            XCTAssertFalse(recognizer.delaysTouchesBegan)
            XCTAssertFalse(recognizer.delaysTouchesEnded)
        }
    }
}

/// Agent Center's Reveal in Files hand-off to the session view.
@MainActor
final class SessionRegistryFilesRevealTests: XCTestCase {
    private func makeLive() -> LiveSession {
        let host = Host(name: "reveal", address: "10.0.0.\(Int.random(in: 1...254))", port: 22, user: "user")
        return LiveSession(session: .ssh(SSHSession(host: host)), hostName: "reveal",
                           hostKey: "ssh:user@\(host.address):22", launchMode: .autoTmux)
    }

    func testRevealIsConsumedOnceByTheShownMatchingSession() {
        let registry = SessionRegistry()
        let live = makeLive(), other = makeLive()
        registry.syncActiveSessions([live, other])
        registry.requestFilesReveal(sessionID: live.id, directory: "/srv/app")
        let token = registry.filesRevealRequest?.token
        XCTAssertNotNil(token)

        XCTAssertNil(registry.takeFilesReveal(sessionID: other.id, carrier: other.session.terminalSession, isShown: true))
        XCTAssertNil(registry.takeFilesReveal(sessionID: live.id, carrier: live.session.terminalSession, isShown: false),
                     "a hidden view waits")
        XCTAssertEqual(registry.filesRevealRequest?.token, token)
        XCTAssertEqual(registry.takeFilesReveal(sessionID: live.id, carrier: live.session.terminalSession, isShown: true),
                       "/srv/app")
        XCTAssertNil(registry.filesRevealRequest)
        XCTAssertNil(registry.takeFilesReveal(sessionID: live.id, carrier: live.session.terminalSession, isShown: true))
    }

    func testExpiredOrForeignCarrierRequestsAreDropped() {
        let registry = SessionRegistry()
        let live = makeLive(), other = makeLive()
        registry.syncActiveSessions([live, other])

        registry.requestFilesReveal(sessionID: live.id, directory: "/srv", lifetime: .seconds(1))
        XCTAssertNil(registry.takeFilesReveal(sessionID: live.id, carrier: live.session.terminalSession, isShown: true,
                                              now: .now.advanced(by: .seconds(2))))
        XCTAssertNil(registry.filesRevealRequest)

        registry.requestFilesReveal(sessionID: live.id, directory: "/srv")
        XCTAssertNil(registry.takeFilesReveal(sessionID: live.id, carrier: other.session.terminalSession, isShown: true))
        XCTAssertNil(registry.filesRevealRequest)
    }

    func testRequestForASessionThatWentAwayIsDropped() {
        let registry = SessionRegistry()
        let live = makeLive(), other = makeLive()
        registry.syncActiveSessions([live, other])
        registry.requestFilesReveal(sessionID: live.id, directory: "/srv")
        registry.syncActiveSessions([live, other])
        XCTAssertNotNil(registry.filesRevealRequest, "an unchanged set keeps it")
        registry.syncActiveSessions([other])
        XCTAssertNil(registry.filesRevealRequest)
    }

    func testOnlyLiveSessionsAndAbsoluteDirectoriesAreAccepted() {
        let registry = SessionRegistry()
        let live = makeLive()
        registry.syncActiveSessions([live])
        registry.requestFilesReveal(sessionID: UUID(), directory: "/srv")
        registry.requestFilesReveal(sessionID: live.id, directory: "relative")
        XCTAssertNil(registry.filesRevealRequest)
    }
}

/// A reply's paragraphs, headings and lists as one native run, so one
/// selection spans them (device report 2026-11-29).
@MainActor
final class AgentTranscriptProseTests: XCTestCase {
    private let style = AgentTranscriptProse.Style(
        isPhone: false, foreground: .label, marker: .secondaryLabel, checked: .systemGreen,
        lineSpacing: 3, contentSize: .large)

    private func blocks(_ source: String) -> [AgentMarkdownNode] {
        AgentMarkdownDocument.parseTranscript(source).blocks
    }

    private func paragraphStyle(_ text: NSAttributedString, at word: String) throws -> NSParagraphStyle {
        let range = (text.string as NSString).range(of: word)
        XCTAssertNotEqual(range.location, NSNotFound, word)
        return try XCTUnwrap(text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)
    }

    func testRunsGroupProseAndLeaveCodeTablesAndRulesStandingAlone() {
        let nodes = blocks("""
        Alpha paragraph.

        - Charlie item
        - Delta item

        ```
        let code = 1
        ```

        ## Heading

        Echo paragraph.

        ---

        - Golf item

          ```
          inner code
          ```
        """)
        let kinds = AgentTranscriptProse.segments(nodes).map { segment -> String in
            switch segment {
            case .prose(let run): "prose(" + run.map { "\($0.kind)" }.joined(separator: ",") + ")"
            case .block(let node): "\(node.kind)"
            }
        }
        XCTAssertEqual(kinds, ["prose(paragraph,unorderedList)", "codeBlock", "prose(heading,paragraph)",
                               "thematicBreak", "unorderedList"])
    }

    func testListItemsHangTheirTextBesideTheMarkerColumn() throws {
        let text = AgentTranscriptProse.attributedText(blocks("""
        Alpha paragraph.

        - Charlie item
        - Delta item
          - Nested item

        3. Hotel item
        """), style: style)
        XCTAssertEqual(text.string, "Alpha paragraph.\n\t•\tCharlie item\n\t•\tDelta item\n\t•\tNested item\n\t3.\tHotel item")
        let alpha = try paragraphStyle(text, at: "Alpha")
        XCTAssertEqual(alpha.paragraphSpacingBefore, 0)
        let charlie = try paragraphStyle(text, at: "Charlie")
        XCTAssertEqual(charlie.firstLineHeadIndent, 0)
        XCTAssertEqual(charlie.headIndent, 25)
        XCTAssertEqual(charlie.tabStops.map(\.location), [18, 25])
        XCTAssertEqual(charlie.tabStops.map(\.alignment), [.right, .left])
        XCTAssertEqual(charlie.lineBreakStrategy, .standard, "wraps like SwiftUI text: no lone last word")
        // VStack spacing between blocks (9) and items (6), less the line
        // spacing the previous paragraph's last line already adds.
        XCTAssertEqual(charlie.paragraphSpacingBefore, 6)
        XCTAssertEqual(try paragraphStyle(text, at: "Delta").paragraphSpacingBefore, 3)
        let nested = try paragraphStyle(text, at: "Nested")
        XCTAssertEqual(nested.firstLineHeadIndent, 25)
        XCTAssertEqual(nested.headIndent, 50)
        XCTAssertEqual(try paragraphStyle(text, at: "Hotel").paragraphSpacingBefore, 6)
        XCTAssertEqual(text.attribute(.foregroundColor, at: (text.string as NSString).range(of: "•").location,
                                      effectiveRange: nil) as? UIColor, .secondaryLabel)
    }

    func testCopyReadsMarkersAsBulletsAndLineBreaksAsNewlines() {
        let text = AgentTranscriptProse.attributedText(blocks("""
        Alpha line one\\
        line two

        - Charlie item
          - Nested item
        - [x] Done item

        1. Hotel item
        """), style: style)
        XCTAssertEqual(AgentTranscriptProse.plainText(text, in: NSRange(location: 0, length: text.length)),
                       "Alpha line one\nline two\n• Charlie item\n  • Nested item\n☑ Done item\n1. Hotel item")
        // UIKit keeps a selection only for a view in a window.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        let view = AgentTranscriptLinkTextView(frame: window.bounds)
        view.isEditable = false
        window.addSubview(view)
        view.attributedText = text
        let from = (text.string as NSString).range(of: "item").location
        let range = NSRange(location: from, length: (text.string as NSString).range(of: "Nested").location - from + 6)
        if #available(iOS 26.0, *) { view.selectedRanges = [range] } else { view.selectedRange = range }
        XCTAssertEqual(view.selectedPlainText, "item\n  • Nested")
        XCTAssertEqual(AgentTranscriptEditMenuHook.selectedText(of: view), "item\n  • Nested")
        // A mixed-direction selection is several ranges: copy only those,
        // not the unselected text between them (review finding).
        let alpha = (text.string as NSString).range(of: "Alpha"), hotel = (text.string as NSString).range(of: "Hotel")
        XCTAssertEqual(AgentTranscriptProse.plainText(text, ranges: [hotel, alpha]), "AlphaHotel")
    }

    // Review: an 18 pt column can't hold "100.", and a partial marker
    // selection copied the whole marker.
    func testAWideMarkerWidensItsListsColumnAndPartialMarkersCopyAsSelected() throws {
        let text = AgentTranscriptProse.attributedText(blocks("""
        99. Ninety nine
        100. One hundred
        """), style: style)
        let hundred = (text.string as NSString).range(of: "100.")
        let markerWidth = ("100." as NSString).size(withAttributes: [
            .font: try XCTUnwrap(text.attribute(.font, at: hundred.location, effectiveRange: nil) as? UIFont)]).width
        XCTAssertGreaterThan(markerWidth, 18)
        let first = try paragraphStyle(text, at: "Ninety")
        XCTAssertEqual(first.tabStops.first?.location, ceil(markerWidth))
        XCTAssertEqual(first.headIndent, ceil(markerWidth) + 7)
        XCTAssertEqual(try paragraphStyle(text, at: "One hundred").headIndent, first.headIndent)
        XCTAssertEqual(AgentTranscriptProse.plainText(text, in: NSRange(location: hundred.location + 1, length: 3)), "00.")
        XCTAssertEqual(AgentTranscriptProse.plainText(text, in: NSRange(location: hundred.location - 1, length: hundred.length + 2)), "100. ")
    }

    func testAQuotesRunKeepsTheQuotesSpacing() throws {
        let text = AgentTranscriptProse.attributedText(blocks("First.\n\nSecond."), style: style, spacing: 7)
        XCTAssertEqual(try paragraphStyle(text, at: "Second").paragraphSpacingBefore, 4)
    }

    func testLinksAndInlineStylesSurviveInARun() throws {
        let text = AgentTranscriptProse.attributedText(blocks("""
        See [the guide](https://example.com/guide) and **bold** `code`.
        """), style: style)
        let guide = (text.string as NSString).range(of: "the guide")
        XCTAssertEqual(text.attribute(.link, at: guide.location, effectiveRange: nil) as? URL, URL(string: "https://example.com/guide"))
        let bold = try XCTUnwrap(text.attribute(.font, at: (text.string as NSString).range(of: "bold").location, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.traitBold))
        let code = try XCTUnwrap(text.attribute(.font, at: (text.string as NSString).range(of: "code").location, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(code.fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
    }
}
