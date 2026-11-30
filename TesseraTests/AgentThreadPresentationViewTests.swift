import XCTest
import SwiftUI
import UIKit
import TesseraCore
@testable import Tessera

@MainActor
final class AgentThreadPresentationViewTests: XCTestCase {
    func testShellComposerRuleAndOutgoingStatus() {
        for provider in ["claude", "codex"] {
            for draft in ["!ls", "! ls", " \n!ls", "\u{0085}!ls"] {
                XCTAssertNotNil(AgentTextInsertion.shellCommand(provider: provider, text: draft))
                XCTAssertEqual(AgentOutgoingPresentation.label(.awaitingReceipt, provider: provider, text: draft), String(localized: "Running command…"))
                XCTAssertEqual(AgentOutgoingPresentation.label(.sending, provider: provider, text: draft), String(localized: "Sending…"))
            }
            XCTAssertNil(AgentTextInsertion.shellCommand(provider: provider, text: "explain !ls"))
            XCTAssertEqual(AgentOutgoingPresentation.label(.awaitingReceipt, provider: provider, text: "ls"), String(localized: "Sent · waiting for transcript…"))
        }
        XCTAssertNil(AgentTextInsertion.shellCommand(provider: "pi", text: "!ls"))
        XCTAssertEqual(AgentOutgoingPresentation.label(.awaitingReceipt, provider: "pi", text: "!ls"), String(localized: "Sent · waiting for transcript…"))
    }

    /// A permission card asks in Title Case, naming the agent and what it
    /// would do; it never shows the bare "permission requested" fallback.
    func testPermissionHeadlinesNameTheAgentAndTheAction() {
        func prompt(_ title: String, question: String? = nil, detail: String? = nil,
                    kind: AgentPromptKind? = nil) -> AgentActionPrompt {
            AgentActionPrompt(title: title, detail: detail, options: [.init(id: "1", label: "Yes", isDefault: true)],
                              token: AgentActionToken(UUID().uuidString)!, kind: kind, question: question)
        }
        func headline(_ prompt: AgentActionPrompt) -> String { AgentActivitySummary.promptHeadline(prompt, agent: "Claude") }
        XCTAssertEqual(AgentActivitySummary.agentName(.claude, fallback: "Claude Code"), "Claude")
        XCTAssertEqual(AgentActivitySummary.agentName(.codex, fallback: "codex"), "Codex")
        let agent = "Claude"
        XCTAssertEqual(headline(prompt("permission requested", detail: "Bash   swift build")),
                       String(localized: "Allow \(agent) to run this command?"))
        XCTAssertEqual(headline(prompt("Permission requested", question: "Run this command?",
                                       detail: "cwd: ~/work\n$ python3 hello.py", kind: .permission)),
                       String(localized: "Allow \(agent) to run this command?"))
        XCTAssertEqual(headline(prompt("Bash command", question: "Do you want to proceed?")),
                       String(localized: "Allow \(agent) to run this command?"))
        XCTAssertEqual(headline(prompt("Edit file", question: "Do you want to make this edit to main.swift?")),
                       String(localized: "Allow \(agent) to make this edit?"))
        XCTAssertEqual(headline(prompt("Create file", question: "Do you want to create notes.md?")),
                       String(localized: "Allow \(agent) to create this file?"))
        XCTAssertEqual(headline(prompt("Fetch", question: "Do you want to allow Claude to fetch this content?")),
                       String(localized: "Allow \(agent) to fetch this page?"))
        XCTAssertEqual(headline(prompt("Read file", question: "Do you want to proceed?")),
                       String(localized: "Allow \(agent) to read this file?"))
        XCTAssertEqual(headline(prompt("Tool use", question: "Do you want to proceed?")),
                       String(localized: "Allow \(agent) to use this tool?"))
        // A plan names no tool: the agent's own words, and "Ready" is no read.
        XCTAssertEqual(headline(prompt("Ready to code?", question: "Would you like to proceed?")), "Ready to code?")
        // A plan that quotes a command still asks about the plan.
        XCTAssertEqual(headline(prompt("Ready to code?", question: "Would you like to proceed?",
                                       detail: "1. Fix the parser\n$ swift test\n2. Commit")), "Ready to code?")
        // A file whose name contains "command" is still an edit; the title decides.
        XCTAssertEqual(headline(prompt("Edit file", question: "Do you want to make this edit to ChangesetCommands.swift?")),
                       String(localized: "Allow \(agent) to make this edit?"))
        XCTAssertEqual(headline(prompt("Edit file", question: "Do you want to make this edit to commands.ts?")),
                       String(localized: "Allow \(agent) to make this edit?"))
        XCTAssertEqual(headline(prompt("Permission requested", question: "Exit plan mode?")), "Exit plan mode?")
        XCTAssertEqual(headline(prompt("permission requested")), String(localized: "Allow \(agent) to continue?"))
        XCTAssertEqual(headline(prompt("", question: "Do you want to proceed?")), String(localized: "Allow \(agent) to continue?"))
        // Questions keep their own title.
        XCTAssertEqual(headline(prompt("Database", question: "Which database?", kind: .question)), "Database")
    }

    func testShortPermissionDetailStillOffersDisclosureOnNarrowLayouts() {
        let detail = Array(repeating: "a wrapped command argument", count: 8).joined(separator: "\n")
        XCTAssertLessThan(detail.count, 240)
        XCTAssertTrue(AgentActivitySummary.offersDetailDisclosure(detail, permission: true))
        XCTAssertFalse(AgentActivitySummary.offersDetailDisclosure(detail, permission: false))
    }

    /// A phone-width Codex card put "Yes, and don't ask again for commands
    /// that start with `npm test -- billing`" on one line past the card's
    /// edge: the flow layout measured every option at its single-line width.
    func testFlowLayoutWrapsAnOptionWiderThanItsRow() {
        let long = "Yes, and don't ask again for commands that start with `npm test -- billing`"
        func height(_ label: String, width: CGFloat) -> CGFloat {
            UIHostingController(rootView: AgentCenterV2FlowLayout(spacing: 7) {
                Text("Yes, proceed")
                Text(label).fixedSize(horizontal: false, vertical: true)
            }.font(.system(size: 15))).sizeThatFits(in: CGSize(width: width, height: 2_000)).height
        }
        let oneLine = height("No", width: 200)
        let wrapped = height(long, width: 200)
        // Short options share a row; the long one takes rows of its own and wraps.
        XCTAssertLessThan(oneLine, 40)
        XCTAssertGreaterThan(wrapped, oneLine * 3)
        // Wide enough for one line, it keeps its single-line size.
        XCTAssertEqual(height(long, width: 1_000), oneLine, accuracy: 1)
    }

    func testThreadRowAccessibilityStatusIncludesAttention() {
        XCTAssertEqual(AgentThreadDot.accessibilityStatus(status: .working, attention: .none), String(localized: "Working"))
        XCTAssertEqual(AgentThreadDot.accessibilityStatus(status: .working, attention: .needsYou),
                       [String(localized: "Working"), ProgramStatusWords.blocked(nil)].joined(separator: ", "))
        XCTAssertEqual(AgentThreadDot.accessibilityStatus(status: .waitingForInput, attention: .needsYou), ProgramStatusWords.blocked(nil))
    }

    /// A phone on its side lays Agent Center out one screen at a time, so an
    /// open thread fills the screen and hides the tab bar as in portrait.
    func testCompactHeightKeepsAgentCenterToOneScreenAtATime() {
        for width: CGFloat in [667, 734, 874, 932] {
            XCTAssertEqual(AgentAnswerDeckPolicy.layout(width: width, includesNavigationSidebar: false, railMode: false,
                                                        laptop: false, compactHeight: true), .narrow, "\(width)")
            XCTAssertEqual(AgentAnswerDeckPolicy.layout(width: width, includesNavigationSidebar: false, railMode: false,
                                                        laptop: false, compactHeight: false), .twoColumns, "\(width)")
            XCTAssertEqual(AgentAnswerDeckPolicy.layout(width: width, includesNavigationSidebar: false, railMode: false,
                                                        laptop: true, compactHeight: true), .laptop, "\(width)")
        }
    }

    func testGlassHeaderFallsBackToLeadingTitleAtNarrowWidths() {
        // 680 pt detail minus its two 22 pt margins. Symmetric 141 pt
        // insets previously left only 354 pt even for a 400 pt title.
        let narrow = AgentThreadHeaderLayout.titleFrame(width: 636, glyphWidth: 26, actionsWidth: 132, titleWidth: 400)
        XCTAssertEqual(narrow.minX, 35)
        XCTAssertEqual(narrow.width, 400)
        let long = AgentThreadHeaderLayout.titleFrame(width: 636, glyphWidth: 26, actionsWidth: 132, titleWidth: 700)
        XCTAssertEqual(long.minX, 35)
        XCTAssertEqual(long.maxX, 495)
        let wide = AgentThreadHeaderLayout.titleFrame(width: 1000, glyphWidth: 26, actionsWidth: 132, titleWidth: 400)
        XCTAssertEqual(wide.midX, 500)
        XCTAssertEqual(wide.width, 400)
        let column = AgentThreadHeaderLayout.titleFrame(width: 335, glyphWidth: 26, actionsWidth: 132, titleWidth: 400)
        XCTAssertEqual(column.minX, 35)
        XCTAssertEqual(column.width, 159)
        let tiny = AgentThreadHeaderLayout.titleFrame(width: 160, glyphWidth: 26, actionsWidth: 132, titleWidth: 400)
        XCTAssertEqual(tiny.width, 0)
    }

    func testThreadPaneClipExtendsOnlyIntoBoundedChromeInsets() {
        let pane = CGRect(x: 12, y: 20, width: 390, height: 600)
        XCTAssertEqual(AgentThreadPaneClip(topInset: 0).path(in: pane).boundingRect, pane)
        XCTAssertEqual(AgentThreadPaneClip(topInset: -20).path(in: pane).boundingRect, pane)
        XCTAssertEqual(AgentThreadPaneClip(topInset: 64).path(in: pane).boundingRect,
                       CGRect(x: 12, y: -44, width: 390, height: 664))
        XCTAssertEqual(AgentThreadPaneClip(topInset: 0, bottomInset: 66).path(in: pane).boundingRect,
                       CGRect(x: 12, y: 20, width: 390, height: 666))
        XCTAssertEqual(AgentThreadPaneClip(topInset: 64, bottomInset: -8).path(in: pane).boundingRect,
                       CGRect(x: 12, y: -44, width: 390, height: 664))
    }

    func testThreadPaneBottomUnderlapExcludesKeyboardAndPreservesLaptopDeck() {
        for containerInset in [CGFloat(20), CGFloat(34)] {
            XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: containerInset,
                containerBottomInset: containerInset, transcriptBottomUnderlap: 0), containerInset)
            XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: containerInset + 1,
                containerBottomInset: containerInset, transcriptBottomUnderlap: 0), containerInset)
            XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: containerInset + 1.01,
                containerBottomInset: containerInset, transcriptBottomUnderlap: 0), 0)
            XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: 300,
                containerBottomInset: containerInset, transcriptBottomUnderlap: 0), 0)
            XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: containerInset,
                containerBottomInset: containerInset, transcriptBottomUnderlap: 66), 66)
            XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: false, paneBottomInset: containerInset,
                containerBottomInset: containerInset, transcriptBottomUnderlap: 66), 0)
        }
        XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: 0,
            containerBottomInset: 0, transcriptBottomUnderlap: 66), 66)
        XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: 300,
            containerBottomInset: 0, transcriptBottomUnderlap: 66), 66)
    }

    /// List, Form and NavigationStack pages extend into a SwiftUI leading safe
    /// area without insetting their rows (Settings and Agent Center drew under
    /// the glass sidebar), so only Artifacts and the landing page are mirrored.
    func testSidebarUnderlayMirrorsOnlyPagesThatInsetThemselves() {
        XCTAssertTrue(SidebarUnderlayLayout.mirrors(.artifacts))
        XCTAssertTrue(SidebarUnderlayLayout.mirrors(nil))
        for padded: SidebarItem in [.agents, .settings, .keys, .knownHosts, .tunnels, .host(UUID())] {
            XCTAssertFalse(SidebarUnderlayLayout.mirrors(padded), "\(padded)")
        }
    }

    func testSidebarUnderlayRestoresOnlyContainerInsetsWithoutAddingToKeyboardAvoidance() {
        for top in [CGFloat(0), 24] {
            for bottom in [CGFloat(0), 20, 34] {
                let container = SidebarUnderlayLayout.Insets(top: top, bottom: bottom)
                for inclusiveBottom in [bottom, bottom + 1, bottom + 1.01, 320] {
                    let keyboardUp = inclusiveBottom > bottom + 1
                    XCTAssertEqual(SidebarUnderlayLayout.keyboardIsUp(containerBottom: bottom,
                                                                     keyboardInclusiveBottom: inclusiveBottom), keyboardUp)
                    let enabled = SidebarUnderlayLayout.restoration(enabled: true, container: container, keyboardUp: keyboardUp)
                    XCTAssertEqual(enabled.top, top)
                    // The foreground never adds the container bottom to keyboard avoidance.
                    XCTAssertEqual(enabled.bottom, keyboardUp ? 0 : bottom)
                    // The pane compares against the shell's reading in both states.
                    let measured = SidebarUnderlayLayout.containerBottom(enabled: true, container: container)
                    XCTAssertEqual(measured, bottom)
                    XCTAssertEqual(AgentThreadPaneClip.bottomUnderlap(floating: true, paneBottomInset: inclusiveBottom,
                        containerBottomInset: measured ?? -1, transcriptBottomUnderlap: 0), keyboardUp ? 0 : bottom)
                    XCTAssertEqual(SidebarUnderlayLayout.restoration(enabled: false, container: container, keyboardUp: keyboardUp), .init())
                    XCTAssertNil(SidebarUnderlayLayout.containerBottom(enabled: false, container: container))
                }
            }
        }
        let clamped = SidebarUnderlayLayout.restoration(enabled: true, container: .init(top: -1, bottom: -20),
                                                        keyboardUp: false)
        XCTAssertEqual(clamped, .init())
        XCTAssertEqual(SidebarUnderlayLayout.containerBottom(enabled: true, container: .init(top: -1, bottom: -20)), 0)
    }

    #if DEBUG
    func testFixtureAppearanceOverridesTokensAsWellAsSystemChrome() {
        let light = DesignTokens.make(mode: .light, accent: .blue)
        let dark = DesignTokens.make(mode: .dark, accent: .blue)
        XCTAssertFalse(AgentCenterV2Fixture.Appearance.dark.tokens(inheriting: light).isLight)
        XCTAssertTrue(AgentCenterV2Fixture.Appearance.light.tokens(inheriting: dark).isLight)
        XCTAssertEqual(AgentCenterV2Fixture.Appearance.system.tokens(inheriting: dark), dark)
        XCTAssertEqual(AgentCenterV2Fixture.Appearance.system.tokens(inheriting: light), light)
    }
    #endif

    // Reduce Transparency cannot be injected into a hosted SwiftUI view (the
    // environment value is read-only), so its solid geometry is a device check.

    private func windowLayout(_ heights: [(String, CGFloat)]) -> AgentWindowLayout {
        var y: CGFloat = 0
        let rows = heights.map { id, height in
            defer { y += height }
            return AgentTranscriptAnchorFrame(id: id, minY: y, height: height, top: y)
        }
        return AgentWindowLayout(rows: rows, height: y)
    }

    func testTwoPrependsWhenNativeSizeArrivesBetweenWindowEdits() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let initial = [("earlier", CGFloat(600)), ("held", 600), ("tail", 400)]
        scroll.contentSize = CGSize(width: 400, height: 1600)
        scroll.contentOffset.y = 790
        let keeper = AgentTranscriptAnchorKeeper()
        keeper.attach(scroll)
        keeper.observeWindow(windowLayout(initial), positioned: true)
        let originalY = 600 - scroll.contentOffset.y

        let first = [("chunk1", CGFloat(650))] + initial
        keeper.willRender(first: "chunk1", positioned: true)
        keeper.observeWindow(windowLayout(first), positioned: true)
        // The rows move on screen only with the new size: no partial move to
        // the old maximum, which would show for a frame as a jump.
        XCTAssertEqual(scroll.contentOffset.y, 790, accuracy: 0.5)
        // UIKit still has the old maximum. Another edit starts before the
        // first size notification, which then arrives before its preferences.
        keeper.willRender(first: "chunk2", positioned: true)
        scroll.contentSize.height = 2250
        XCTAssertEqual(1250 - scroll.contentOffset.y, originalY, accuracy: 0.5)
        keeper.observeWindow(windowLayout([("chunk2", 890)] + first), positioned: true)
        scroll.contentSize.height = 3140
        XCTAssertEqual(2140 - scroll.contentOffset.y, originalY, accuracy: 0.5)
    }

    func testWindowRevisionPreservesHeldRowAcrossEarlyNativeClamp() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.contentSize = CGSize(width: 400, height: 2000)
        scroll.contentOffset.y = 1100
        let keeper = AgentTranscriptAnchorKeeper()
        keeper.attach(scroll)
        keeper.observeWindow(windowLayout([("earlier", 700), ("held", 800), ("tail", 500)]), positioned: true)
        let originalY = 700 - scroll.contentOffset.y
        keeper.willRender(first: "earlier", positioned: true)
        scroll.contentSize.height = 1600
        scroll.contentOffset.y = 800 // layout already constrained the old 1100 to the new maximum
        keeper.observeWindow(windowLayout([("earlier", 300), ("held", 800), ("tail", 500)]), positioned: true)
        XCTAssertEqual(300 - scroll.contentOffset.y, originalY, accuracy: 0.5)
    }

    func testChangingChromeMaterialKeepsTheMountedReaderAndFollower() throws {
        let key = "tessera.pref.chromeMaterial"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        for wide in [false, true] {
            for follows in [false, true] {
                let appearance = AppearancePreferences()
                appearance.chromeMaterial = .solid
                let model = try makeModel(messageCount: 100)
                let store = AgentThreadPresentationStore()
                let id = try XCTUnwrap(model.selectedThreadID)
                if !follows {
                    var held = AgentThreadPresentationState()
                    held.followingLatest = false
                    held.visibleRowID = "m20#0"
                    held.renderedLowerID = "m10#0"; held.renderedUpperID = "m40#0"
                    held.positionedThread = id; held.windowAtLiveHead = true
                    seed(held, for: id, in: store)
                }
                let controller = UIHostingController(rootView: Host(model: model, store: store, wide: wide).environment(appearance))
                let window = try mount(controller)
                defer { unmount(window) }
                for _ in 0..<3 { settle(controller) }
                let scroll = try transcriptScroll(in: controller.view)
                let input = try composer(in: controller.view)
                // Include a place inside a row, not just its .top landing.
                if !follows { scroll.contentOffset.y += 27; settle(controller) }
                let offset = scroll.contentOffset.y + scroll.adjustedContentInset.top
                let readingHeight = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
                let readingTop = scroll.convert(scroll.bounds, to: controller.view).minY + scroll.adjustedContentInset.top
                for material in [ChromeMaterial.frosted, .liquidGlass, .solid, .frosted] {
                    appearance.chromeMaterial = material
                    for _ in 0..<2 { settle(controller) }
                    let changed = try transcriptScroll(in: controller.view)
                    XCTAssertTrue(changed === scroll, "Changing material must not remount the transcript")
                    XCTAssertTrue(try composer(in: controller.view) === input, "Draft/focus ownership must survive")
                    let inset = changed.adjustedContentInset.top
                    let frame = changed.convert(changed.bounds, to: controller.view)
                    if material != .solid {
                        XCTAssertGreaterThan(inset, 20, "The scroll frame must include the top chrome")
                        XCTAssertLessThan(frame.minY, readingTop - 20)
                    }
                    XCTAssertEqual(frame.minY + inset, readingTop, accuracy: 2, "The reading origin stays below chrome")
                    XCTAssertEqual(changed.bounds.height - inset - changed.adjustedContentInset.bottom, readingHeight, accuracy: 2)
                    XCTAssertEqual(changed.contentOffset.y + inset, follows ? maximumOffset(changed) + inset : offset, accuracy: 2,
                                   "\(material), wide=\(wide), follows=\(follows)")
                }
            }
        }
    }

    func testContainerReplacementHoldsTheHistoryAnchorAndExpandedTools() throws {
        // A pan toward older rows the reader last made is retained with
        // them; it reveals nothing until a new gesture resumes paging.
        for (atLiveHead, demand) in [(true, ""), (false, ""), (true, "before"), (false, "before")] {
            let model = try makeModel(messageCount: 100, atLiveHead: atLiveHead)
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            var held = AgentThreadPresentationState()
            held.historyDemand = demand
            held.followingLatest = false
            held.visibleRowID = "m20#0"
            held.renderedLowerID = "m10#0"
            held.renderedUpperID = "m40#0"
            held.expandedToolEntries = ["tools#0"]
            held.positionedThread = threadID
            held.windowAtLiveHead = atLiveHead
            seed(held, for: threadID, in: store)
            var pins: [String?] = []
            model.onAction = { if case .viewportAnchor(_, let recordID) = $0 { pins.append(recordID) } }
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
            let window = try mount(controller)
            defer { unmount(window) }
            settle(controller)
            let anchor = try XCTUnwrap(pins.last ?? nil, "a held reader must pin a retained record, rather than follow the tail")
            XCTAssertEqual(anchor, "m20")
            pins = []
            controller.rootView = Host(model: model, store: store, wide: true)
            settle(controller)
            XCTAssertEqual(try XCTUnwrap(pins.last ?? nil), anchor)
            controller.rootView = Host(model: model, store: store, wide: false, shown: false)
            settle(controller)
            let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertFalse(saved.followingLatest)
            XCTAssertEqual(saved.expandedToolEntries, ["tools#0"])
            XCTAssertEqual(saved.visibleRowID, "m20#0")
            // The reader's row lands before paging reads the edges, so no
            // restore takes the unscrolled top for an exposed one and
            // reveals rows above the range they held.
            XCTAssertEqual(saved.renderedLowerID, "m10#0", "demand \(demand)")
        }
    }

    /// A reader halfway down a reply that spans screens returns there, not
    /// to its first line, after narrow → wide → narrow and a hide.
    func testATallQuestionLandsAtItsTopOnceAndAShortOneStaysOnTheTail() throws {
        // 300 pt is about the laptop's upper half for the whole detail. A
        // reply taller than the viewport above the question puts the reader
        // inside it after the move, which must be kept to the point.
        for (options, height, lands, tall) in [(9, CGFloat(300), true, false), (9, CGFloat(300), true, true),
                                               (2, CGFloat(700), false, false)] {
            let model = try makeModel(messageCount: 40, atLiveHead: true, tallIndex: tall ? 39 : nil,
                                      prompt: question(options: options))
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            let card = CardBox()
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false, height: height, card: card))
            let window = try mount(controller)
            defer { unmount(window) }
            for _ in 0..<3 { settle(controller) }
            let scroll = try transcriptScroll(in: controller.view)
            let viewport = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
            let bottom = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            let offset = scroll.contentOffset.y
            let cardHeight = try XCTUnwrap(card.frame?.height, "the card reports its frame")
            XCTAssertEqual(cardHeight > viewport - 2 * AgentPromptLanding.margin, lands, "\(options) options: \(cardHeight) in \(viewport)")
            if lands {
                // The card's top sits a margin below the viewport's: below
                // the card only its timestamp and the stack's padding remain.
                let below = bottom - offset - (cardHeight + AgentPromptLanding.margin - viewport)
                XCTAssertGreaterThanOrEqual(below, -1, "the card's top is on screen")
                XCTAssertLessThan(below, 80, "the landing is the card's top, not somewhere above it")
            } else {
                XCTAssertEqual(offset, bottom, accuracy: 1, "a question that fits stays on the tail")
            }
            if lands {
                // Read on into the question without a pan: hidden and shown
                // again, the reader is where they were inside it.
                let inside = min(bottom, offset + 60)
                scroll.contentOffset.y = inside
                settle(controller)
                controller.rootView = Host(model: model, store: store, wide: false, height: height, shown: false, card: card)
                settle(controller)
                controller.rootView = Host(model: model, store: store, wide: false, height: height, card: card)
                for _ in 0..<3 { settle(controller) }
                XCTAssertEqual(try transcriptScroll(in: controller.view).contentOffset.y, inside, accuracy: 4,
                               "the reader's place inside the question they landed on")
            }
            // Only once: the reader may scroll on, and layout never pulls
            // them back to the card. VoiceOver and a keyboard scroll with no
            // pan, as this does.
            let moved = max(0, offset - 400)
            let reading = try transcriptScroll(in: controller.view)
            reading.contentOffset.y = moved
            settle(controller)
            if lands {
                XCTAssertEqual(reading.contentOffset.y, moved, accuracy: 1)
                // Hidden and shown again, the reader returns to the row they
                // moved to, not to the question that landed them.
                controller.rootView = Host(model: model, store: store, wide: false, height: height, shown: false, card: card)
                settle(controller)
                controller.rootView = Host(model: model, store: store, wide: false, height: height, card: card)
                for _ in 0..<3 { settle(controller) }
                let returned = try transcriptScroll(in: controller.view).contentOffset.y
                if tall {
                    XCTAssertEqual(returned, moved, accuracy: 4, "the reader returns to their place inside the long reply")
                } else {
                    // The viewport top may have been in the gap above that row.
                    XCTAssertLessThanOrEqual(returned, moved + 8, "the reader's top row, at most a row gap below where they were")
                    XCTAssertGreaterThan(returned, moved - 150, "the reader returns to their row, not one far above it")
                }
            }
            controller.rootView = Host(model: model, store: store, wide: false, height: height, shown: false, card: card)
            settle(controller)
            let state = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertEqual(state.followingLatest, !lands, "\(options) options")
            if lands {
                let row = try XCTUnwrap(state.visibleRowID)
                XCTAssertFalse(["question#0", "tools#0"].contains(row), "\(row): the reader moved on from the landing")
                if tall {
                    XCTAssertEqual(row, "m39#0")
                    XCTAssertGreaterThan(state.visibleRowFraction ?? 0, 0, "how far into the long reply the reader was")
                }
            }
        }
    }

    /// L-11 across a pose: a reader the tall question landed on in book,
    /// off the tail, keeps that place when laptop rebuilds the detail in its
    /// shorter upper half, which can lay out first at no height while the
    /// pose changes; it never opens at the conversation's top.
    func testALandedReaderKeepsItsPlaceWhenTheDetailMovesIntoAShorterContainer() throws {
        for (passesThroughZero, returnedFromHistory) in [(false, false), (true, false), (false, true)] {
            let model = try makeModel(messageCount: 40, atLiveHead: true, prompt: question(options: 9))
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            if returnedFromHistory {
                // Return to latest follows the tail again and leaves the
                // scroll position on the history row the reader had reached.
                var held = AgentThreadPresentationState()
                held.followingLatest = true
                held.visibleRowID = "m5#0"
                seed(held, for: threadID, in: store)
            }
            let card = CardBox()
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false, height: 700, card: card))
            let window = try mount(controller)
            defer { unmount(window) }
            for _ in 0..<3 { settle(controller) }
            let book = try transcriptScroll(in: controller.view)
            XCTAssertGreaterThan(book.contentOffset.y, 200, "the question landed well below the conversation's top")
            XCTAssertLessThan(book.contentOffset.y, maximumOffset(book) - 1, "the landing left the tail")
            if passesThroughZero {
                controller.rootView = Host(model: model, store: store, wide: true, height: 0, card: card)
                settle(controller)
            }
            controller.rootView = Host(model: model, store: store, wide: true, height: 300, card: card)
            for _ in 0..<3 { settle(controller) }
            // iOS 26 can apply the new root view several settles late under
            // load: wait for the rebuilt transcript rather than read the old one.
            var rebuilt = try? transcriptScroll(in: controller.view)
            let deadline = Date().addingTimeInterval(5)
            while rebuilt == nil || rebuilt === book, Date() < deadline {
                settle(controller)
                rebuilt = try? transcriptScroll(in: controller.view)
            }
            for _ in 0..<2 { settle(controller) }
            let laptop = try transcriptScroll(in: controller.view)
            XCTAssertFalse(laptop === book, "the detail was rebuilt")
            let cardFrame = try XCTUnwrap(card.frame, "the card reports its frame")
            // The row stack spans the scroll content, so the card's top below
            // the viewport's is its row-stack top less the visible top.
            let cardTop = cardFrame.minY - laptop.contentOffset.y - laptop.adjustedContentInset.top
            XCTAssertGreaterThan(laptop.contentOffset.y, 200,
                                 "through zero \(passesThroughZero): the reader opened at the top, not where it was")
            XCTAssertGreaterThan(cardTop, -1, "through zero \(passesThroughZero): the card's top is on screen")
            XCTAssertLessThan(cardTop, 40, "through zero \(passesThroughZero): the reader is on the card's top")
            controller.rootView = Host(model: model, store: store, wide: true, height: 300, shown: false, card: card)
            settle(controller)
            let state = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertFalse(state.followingLatest)
            XCTAssertEqual(state.visibleRowID, "question#0", "returned from history \(returnedFromHistory): the landed row is the held one")
        }
    }

    func testThePromptLandingIsDecidedOncePerPrompt() {
        let token = AgentActionToken("landing")!
        let tall = AgentPromptCardFrame(token: token, frame: CGRect(x: 0, y: 900, width: 300, height: 500))
        let short = AgentPromptCardFrame(token: token, frame: CGRect(x: 0, y: 900, width: 300, height: 120))
        func decide(_ card: AgentPromptCardFrame?, decided: AgentActionToken? = nil, waiting: Bool = true,
                    following: Bool = true, positioned: Bool = true, height: CGFloat = 240) -> AgentPromptLanding? {
            AgentPromptLanding.decide(card, decided: decided, waiting: waiting, following: following,
                                      positioned: positioned, viewportHeight: height)
        }
        XCTAssertEqual(decide(tall), AgentPromptLanding(token: token, rowY: 900))
        XCTAssertEqual(decide(short), AgentPromptLanding(token: token, rowY: nil))
        XCTAssertEqual(decide(short, height: 120), AgentPromptLanding(token: token, rowY: 900))
        XCTAssertNil(decide(tall, decided: token))
        XCTAssertNil(decide(tall, waiting: false))
        XCTAssertNil(decide(tall, following: false))
        XCTAssertNil(decide(tall, positioned: false))
        XCTAssertNil(decide(nil))
        XCTAssertNil(decide(tall, height: 0))
    }

    func testAHeldReaderReturnsToTheSamePlaceInsideALongReply() throws {
        let model = try makeModel(messageCount: 30, tallIndex: 20)
        let threadID = try XCTUnwrap(model.selectedThreadID)
        let store = AgentThreadPresentationStore()
        var held = AgentThreadPresentationState()
        held.followingLatest = false
        held.visibleRowID = "m20#0"
        held.positionedThread = threadID
        held.windowAtLiveHead = true
        seed(held, for: threadID, in: store)
        let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
        let window = try mount(controller)
        defer { unmount(window) }
        settle(controller)
        let scroll = try transcriptScroll(in: controller.view)
        scroll.contentOffset.y += 1_500
        settle(controller)
        controller.rootView = Host(model: model, store: store, wide: false, shown: false)
        settle(controller)
        let before = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
        XCTAssertEqual(before.visibleRowID, "m20#0", "the long reply is still the top row")
        let fraction = try XCTUnwrap(before.visibleRowFraction)
        XCTAssertGreaterThan(fraction, 0.15)
        XCTAssertLessThan(fraction, 0.9)

        seed(before, for: threadID, in: store)
        for wide in [false, true, false] {
            controller.rootView = Host(model: model, store: store, wide: wide)
            settle(controller)
        }
        controller.rootView = Host(model: model, store: store, wide: false, shown: false)
        settle(controller)
        let after = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
        XCTAssertEqual(after.visibleRowID, "m20#0")
        XCTAssertEqual(try XCTUnwrap(after.visibleRowFraction), fraction, accuracy: 0.05)
    }

    /// A reader whose top row starts below the viewport's top, the rows
    /// before it showing, returns to exactly that offset. The gap is kept
    /// in points: older rows paged in above keep the scroll position's row,
    /// so it can be several rows tall (70 here), and it belongs to those
    /// rows, so a tall reply below it does not scale it: the rows above m12
    /// are the same either way, so the same gap lands at the same offset.
    func testAHeldReaderKeepsASliverOfTheRowAboveItsTopRow() throws {
        var landings: [String: CGFloat] = [:]
        for (seeded, tall): (CGFloat, Int?) in [(15, nil), (70, nil), (32, nil), (32, 12)] {
            let model = try makeModel(messageCount: 30, tallIndex: tall)
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            var held = AgentThreadPresentationState()
            held.followingLatest = false
            held.visibleRowID = "m12#0"
            held.visibleRowFraction = 0
            held.visibleRowGap = seeded
            held.positionedThread = threadID
            held.windowAtLiveHead = true
            seed(held, for: threadID, in: store)
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
            let window = try mount(controller)
            defer { unmount(window) }
            settle(controller)
            let landed = try transcriptScroll(in: controller.view).contentOffset.y
            for _ in 0..<2 {
                controller.rootView = Host(model: model, store: store, wide: false, shown: false)
                settle(controller)
                controller.rootView = Host(model: model, store: store, wide: false)
                settle(controller)
            }
            // The reader's place on screen is the oracle: which row names it
            // is the scroll position's choice.
            XCTAssertEqual(try transcriptScroll(in: controller.view).contentOffset.y, landed, accuracy: 1,
                           "two returns land where the first did (gap \(seeded))")
            controller.rootView = Host(model: model, store: store, wide: false, shown: false)
            settle(controller)
            let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            if saved.visibleRowID == "m12#0" {
                XCTAssertEqual(try XCTUnwrap(saved.visibleRowGap), seeded, accuracy: 1, "the rows above the row survive, in points")
                XCTAssertEqual(saved.visibleRowFraction, 0)
            }
            landings["\(seeded)-\(tall ?? -1)"] = landed
            print("SLIVER_ROW gap=\(seeded) tall=\(tall.map(String.init) ?? "-") saved=\(saved.visibleRowID ?? "-") savedGap=\(saved.visibleRowGap.map { "\($0)" } ?? "-") landed=\(landed)")
        }
        let short = try XCTUnwrap(landings["32.0--1"]), tall = try XCTUnwrap(landings["32.0-12"])
        XCTAssertEqual(tall, short, accuracy: 1, "the gap above a tall reply is the gap above a short one")
    }

    /// A held live-tail range can lose the context above its reader, or the
    /// reader's row itself, while hidden. Only that reader pins a range on
    /// return; a follower still opens on the newly appended tail.
    func testAHiddenLiveTailReaderKeepsItsRowAndGapAcrossAppends() throws {
        for wide in [false, true] {
            for appended in [2, 10] {
                for following in [false, true] {
                    let model = try makeModel(messageCount: 0)
                    let threadID = try XCTUnwrap(model.selectedThreadID)
                    let initial = try XCTUnwrap(model.threadSnapshots[threadID])
                    // Each row costs exactly 1,000: the initial 8k tail is
                    // m22...m29, with three rows above m25. Two appends leave
                    // only one above it; ten exclude it altogether.
                    let messages = (0..<(30 + appended)).map { index in
                        let prefix = "message \(index) · "
                        return AgentMessage(recordID: "m\(index)", role: .assistant, displayTime: nil,
                            blocks: [.text(prefix + String(String(repeating: "retained prose ", count: 50)
                                .prefix(600 - prefix.utf8.count)))])
                    }
                    model.apply(thread: .init(summary: initial.summary, messages: Array(messages.prefix(30)),
                        cursor: initial.cursor, hasMore: initial.hasMore, binding: initial.binding,
                        ingestionWindow: initial.ingestionWindow))
                    let store = AgentThreadPresentationStore()
                    var held = AgentThreadPresentationState()
                    held.followingLatest = following
                    held.visibleRowID = "m25#0"
                    held.visibleRowFraction = 0
                    held.visibleRowGap = 32
                    held.positionedThread = threadID
                    held.windowAtLiveHead = true
                    seed(held, for: threadID, in: store)
                    var visibleNewest: [String] = []
                    model.onAction = {
                        if case .newestRecordVisible(_, let recordID) = $0 { visibleNewest.append(recordID) }
                    }
                    let controller = UIHostingController(rootView: Host(model: model, store: store, wide: wide, height: 400))
                    let window = try mount(controller)
                    defer { unmount(window) }
                    settle(controller)
                    controller.rootView = Host(model: model, store: store, wide: wide, height: 400, shown: false)
                    settle(controller, transcriptShown: false)
                    let before = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
                    XCTAssertEqual(before.followingLatest, following)
                    XCTAssertNil(before.renderedLowerID, "the reader starts inside an unpinned live tail")
                    XCTAssertNil(before.renderedUpperID)
                    if !following {
                        XCTAssertEqual(before.visibleRowID, "m25#0")
                        XCTAssertEqual(try XCTUnwrap(before.visibleRowGap), 32, accuracy: 1)
                    }
                    seed(before, for: threadID, in: store)
                    visibleNewest = []
                    model.apply(thread: .init(summary: initial.summary, messages: messages,
                        cursor: initial.cursor, hasMore: initial.hasMore, binding: initial.binding,
                        ingestionWindow: initial.ingestionWindow))
                    settle(controller)
                    XCTAssertTrue(visibleNewest.isEmpty, "the transcript is hidden while rows append")
                    controller.rootView = Host(model: model, store: store, wide: wide, height: 400)
                    settle(controller, transcriptShown: true)
                    for _ in 0..<3 { settle(controller) }
                    if following {
                        let scroll = try transcriptScroll(in: controller.view)
                        XCTAssertEqual(scroll.contentOffset.y, maximumOffset(scroll), accuracy: 1)
                        XCTAssertEqual(visibleNewest.last, "m\(29 + appended)")
                    }
                    // Return twice: the range must outlive the consumed
                    // restored anchor, along with the reader's row and gap.
                    for _ in 0..<2 {
                        controller.rootView = Host(model: model, store: store, wide: wide, height: 400, shown: false)
                        settle(controller, transcriptShown: false)
                        let after = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
                        XCTAssertEqual(after.followingLatest, following)
                        if following {
                            XCTAssertNil(after.renderedLowerID)
                            XCTAssertNil(after.renderedUpperID)
                        } else {
                            XCTAssertEqual(after.visibleRowID, before.visibleRowID)
                            XCTAssertEqual(try XCTUnwrap(after.visibleRowGap), try XCTUnwrap(before.visibleRowGap), accuracy: 1)
                            XCTAssertEqual(after.visibleRowFraction, 0)
                            XCTAssertEqual(after.renderedLowerID, "m21#0", "four rows precede the restored row")
                        }
                        seed(after, for: threadID, in: store)
                        controller.rootView = Host(model: model, store: store, wide: wide, height: 400)
                        settle(controller, transcriptShown: true)
                    }
                }
            }
        }
    }

    /// A search result opens with its match's first line at the top of the
    /// viewport, also a reply taller than the viewport (a phone, a narrow
    /// Duo pane), whichever side of the viewport it was on: a loaded row
    /// above a following reader, one below a reader at the top, and the page
    /// read around it into a detail that opened empty. Scrolling the least
    /// amount to a tall row above the viewport shows its end.
    func testASearchLandingStartsATallMatchAtItsTop() throws {
        for (approach, count, match) in [("above", 40, 10), ("below", 40, 30), ("seek", 0, 110)] {
            let model = try makeModel(messageCount: count, tallIndex: approach == "seek" ? nil : match)
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            if approach == "below" {
                var held = AgentThreadPresentationState()
                held.followingLatest = false
                held.visibleRowID = "m0#0"
                held.positionedThread = threadID
                held.windowAtLiveHead = true
                seed(held, for: threadID, in: store)
            }
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
            let window = try mount(controller)
            defer { unmount(window) }
            settle(controller)
            XCTAssertTrue(model.beginSearchLanding(.init(threadID: threadID, recordID: "m\(match)", excerpt: "message")))
            if approach == "seek" {
                model.loadingTranscriptThreads.insert(threadID)
                settle(controller)
                let current = try XCTUnwrap(model.threadSnapshots[threadID])
                let page = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"""
                    {"version":2,"epoch":"e","viewportSegmentIDs":["k"],"headSegmentID":"s",
                     "before":"b100","after":"a140","hasOlder":true,"hasNewer":true,"atLiveHead":false,
                     "transition":"seek","retainsOutgoing":false,"olderPageFits":false}
                    """#.utf8))
                model.apply(thread: .init(summary: current.summary, messages: (100..<140).map { index in
                    AgentMessage(recordID: "m\(index)", role: .assistant, displayTime: nil,
                        blocks: [.text("message \(index) · " + String(repeating: "retained prose ", count: index == match ? 900 : 8))])
                }, cursor: "b100", hasMore: true, binding: current.binding, ingestionWindow: page))
                model.loadingTranscriptThreads.remove(threadID)
            }
            settle(controller)
            settle(controller)
            XCTAssertNil(model.searchLanding, "\(approach): the landing finished")
            controller.rootView = Host(model: model, store: store, wide: false, shown: false)
            settle(controller)
            let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertEqual(saved.visibleRowID, "m\(match)#0", approach)
            XCTAssertEqual(saved.visibleRowFraction ?? 1, 0, accuracy: 0.01, "\(approach): the reader starts at the match's first line")
        }
    }

    /// A reader who scrolled up from the live tail by hand has a pinned lower
    /// bound well above the initial tail. Rows appended while another thread
    /// shows must not move them: they return to the row they left.
    func testAReaderWithAPinnedRangeKeepsItsRowAcrossAppendsWhileAway() throws {
        for wide in [true, false] {
            let model = try makeModel(messageCount: 0)
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let initial = try XCTUnwrap(model.threadSnapshots[threadID])
            let messages = (0..<33).map { index in
                let prefix = "message \(index) · "
                return AgentMessage(recordID: "m\(index)", role: .assistant, displayTime: nil,
                    blocks: [.text(prefix + String(String(repeating: "retained prose ", count: 50)
                        .prefix(600 - prefix.utf8.count)))])
            }
            func show(_ count: Int) {
                model.apply(thread: .init(summary: initial.summary, messages: Array(messages.prefix(count)),
                    cursor: initial.cursor, hasMore: initial.hasMore, binding: initial.binding,
                    ingestionWindow: initial.ingestionWindow))
            }
            show(30)
            let store = AgentThreadPresentationStore()
            var held = AgentThreadPresentationState()
            held.followingLatest = false
            held.visibleRowID = "m12#0"
            held.visibleRowFraction = 0
            held.visibleRowGap = 32
            held.renderedLowerID = "m8#0"
            held.positionedThread = threadID
            held.windowAtLiveHead = true
            seed(held, for: threadID, in: store)
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: wide, height: 400))
            let window = try mount(controller)
            defer { unmount(window) }
            for _ in 0..<3 { settle(controller) }
            controller.rootView = Host(model: model, store: store, wide: wide, height: 400, shown: false)
            settle(controller, transcriptShown: false)
            let before = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertFalse(before.followingLatest)
            XCTAssertEqual(before.visibleRowID, "m12#0")
            seed(before, for: threadID, in: store)
            show(33)
            settle(controller)
            controller.rootView = Host(model: model, store: store, wide: wide, height: 400)
            settle(controller, transcriptShown: true)
            for _ in 0..<3 { settle(controller) }
            controller.rootView = Host(model: model, store: store, wide: wide, height: 400, shown: false)
            settle(controller, transcriptShown: false)
            let after = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertFalse(after.followingLatest, "wide=\(wide)")
            XCTAssertEqual(after.visibleRowID, "m12#0", "wide=\(wide)")
            XCTAssertEqual(try XCTUnwrap(after.visibleRowGap), try XCTUnwrap(before.visibleRowGap), accuracy: 2, "wide=\(wide)")
        }
    }

    func testReconnectSeekPreservesExpandedToolChildAndOffset() throws {
        let model = try makeModel(messageCount: 35)
        let threadID = try XCTUnwrap(model.selectedThreadID)
        let current = try XCTUnwrap(model.threadSnapshots[threadID])
        var messages = current.messages
        messages.insert(.init(recordID: "result", role: .tool, displayTime: nil,
            blocks: [.toolResult(preview: String(repeating: "Long tool result line\n", count: 150), truncated: false)]), at: 14)
        model.apply(thread: .init(summary: current.summary, messages: messages, cursor: current.cursor,
            hasMore: true, binding: current.binding, ingestionWindow: current.ingestionWindow))

        let store = AgentThreadPresentationStore()
        let child = "agent-tool-detail:result#0"
        var held = AgentThreadPresentationState()
        held.followingLatest = false
        held.visibleRowID = child
        held.visibleRowFraction = 0.4
        held.positionedThread = threadID
        held.windowAtLiveHead = true
        held.expandedToolEntries = ["result#0"]
        held.expandedBlocks = ["result#0"]
        seed(held, for: threadID, in: store)
        let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
        let window = try mount(controller)
        defer { unmount(window) }
        for _ in 0..<3 { settle(controller) }

        model.loadingTranscriptThreads.insert(threadID)
        XCTAssertTrue(model.beginSearchLanding(.init(threadID: threadID, recordID: "result", excerpt: ""), marked: false))
        settle(controller)
        let seek = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"""
            {"version":2,"epoch":"new","viewportSegmentIDs":["k"],"headSegmentID":"s",
             "before":"before","after":"after","hasOlder":true,"hasNewer":true,"atLiveHead":false,
             "transition":"seek","retainsOutgoing":false,"olderPageFits":false}
            """#.utf8))
        model.apply(thread: .init(summary: current.summary, messages: Array(messages.dropFirst(7)), cursor: current.cursor,
            hasMore: true, binding: current.binding, ingestionWindow: seek))
        model.loadingTranscriptThreads.remove(threadID)
        for _ in 0..<3 { settle(controller) }
        XCTAssertNil(model.searchLanding)

        controller.rootView = Host(model: model, store: store, wide: false, shown: false)
        settle(controller, transcriptShown: false)
        let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
        XCTAssertEqual(saved.visibleRowID, child)
        XCTAssertEqual(try XCTUnwrap(saved.visibleRowFraction), 0.4, accuracy: 0.03)
    }

    /// A page read around a match into a detail that opened empty shows its
    /// newest rows for at least a frame before the match lands. The edge
    /// reveals that range set off must not pin it back over the landing's,
    /// which left the match outside the rendered rows (iPad cold 3a: the
    /// detail rested on a later record, with the match never drawn). Only
    /// the wide layout orders the tasks that way today.
    func testASeekPageLandsAtItsMatchWhenItsNewestRowsShowFirst() throws {
        for wide in [false, true] {
            let model = try makeModel(messageCount: 0)
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: wide))
            let window = try mount(controller)
            defer { unmount(window) }
            settle(controller)
            // Rows of even height, far more than the rendered budget holds,
            // with the match mid-page, as m9-long's.
            XCTAssertTrue(model.beginSearchLanding(.init(threadID: threadID, recordID: "m1025", excerpt: "m9 record 1025")))
            model.loadingTranscriptThreads.insert(threadID)
            settle(controller)
            let current = try XCTUnwrap(model.threadSnapshots[threadID])
            let page = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"""
                {"version":2,"epoch":"e","viewportSegmentIDs":["k"],"headSegmentID":"s",
                 "before":"b1000","after":"a1050","hasOlder":true,"hasNewer":true,"atLiveHead":false,
                 "transition":"seek","retainsOutgoing":false,"olderPageFits":false}
                """#.utf8))
            model.apply(thread: .init(summary: current.summary, messages: (1000...1050).map { index in
                AgentMessage(recordID: "m\(index)", role: .user, displayTime: nil,
                    blocks: [.text("m9 record \(index) " + String(repeating: "x", count: 2_900))])
            }, cursor: "b1000", hasMore: true, binding: current.binding, ingestionWindow: page))
            model.loadingTranscriptThreads.remove(threadID)
            for _ in 0..<3 { settle(controller) }
            XCTAssertNil(model.searchLanding, "wide \(wide): the landing finished")
            controller.rootView = Host(model: model, store: store, wide: wide, shown: false)
            settle(controller)
            let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertEqual(saved.visibleRowID, "m1025#0", "wide \(wide)")
            func record(_ id: String?) -> Int? { id.flatMap { Int($0.dropFirst().prefix { $0 != "#" }) } }
            let lower = try XCTUnwrap(record(saved.renderedLowerID), "wide \(wide)")
            let upper = record(saved.renderedUpperID) ?? 1050
            XCTAssertTrue((lower...upper).contains(1025), "wide \(wide): rendered \(lower)...\(upper) must hold the match")
        }
    }

    /// A notification opens the detail at the newest page whatever place its
    /// reader kept: mounted with that request or shown when it comes, the
    /// detail follows the newest page and reports no old row for a later
    /// connection to read.
    func testANotificationOpensTheDetailAtTheNewestPage() throws {
        for mounted in [false, true] {
            let model = try makeModel(messageCount: 40)
            let threadID = try XCTUnwrap(model.selectedThreadID)
            let store = AgentThreadPresentationStore()
            var held = AgentThreadPresentationState()
            held.followingLatest = false
            held.visibleRowID = "m20#0"
            held.positionedThread = threadID
            held.windowAtLiveHead = true
            seed(held, for: threadID, in: store)
            var pins: [String?] = []
            model.onAction = { if case .viewportAnchor(_, let recordID) = $0 { pins.append(recordID) } }
            if !mounted { model.requestLatestOpening(threadID) }
            let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
            let window = try mount(controller)
            defer { unmount(window) }
            settle(controller)
            if mounted {
                XCTAssertEqual(pins.last, "m20", "the kept place shows until the notification")
                model.requestLatestOpening(threadID)
                settle(controller)
            }
            settle(controller)
            XCTAssertNil(model.latestOpening, "mounted \(mounted): the detail took the request")
            XCTAssertFalse(pins.isEmpty, "mounted \(mounted)")
            XCTAssertEqual(pins.last, String?.none, "mounted \(mounted): following, so no row to read later")
            if !mounted { XCTAssertFalse(pins.contains("m20"), "the old row is never reported") }
            controller.rootView = Host(model: model, store: store, wide: false, shown: false)
            settle(controller)
            let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
            XCTAssertTrue(saved.followingLatest, "mounted \(mounted)")
        }
    }

    /// Single-block disclosures are the detail's state: an open result stays
    /// open across a container swap, and only that block opens.
    func testOpenBlockDisclosuresSurviveTheContainerSwap() throws {
        let model = try makeModel(messageCount: 3)
        let threadID = try XCTUnwrap(model.selectedThreadID)
        let store = AgentThreadPresentationStore()
        var held = AgentThreadPresentationState()
        held.expandedToolEntries = ["tools#0"]
        held.expandedBlocks = ["tools#0"]
        seed(held, for: threadID, in: store)
        let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
        let window = try mount(controller)
        defer { unmount(window) }
        settle(controller)
        controller.rootView = Host(model: model, store: store, wide: true)
        settle(controller)
        controller.rootView = Host(model: model, store: store, wide: false, shown: false)
        settle(controller)
        let saved = try XCTUnwrap(store.mountReader(for: threadID, owner: UUID(), snapshot: { .init() }))
        XCTAssertEqual(saved.expandedBlocks, ["tools#0"])

        // The card reads the detail's set: open is taller than closed.
        func height(_ open: Set<String>) -> CGFloat {
            let disclosures = AgentBlockDisclosures()
            disclosures.expanded = open
            let message = AgentMessage(recordID: "tools", role: .assistant, displayTime: nil,
                                       blocks: [.toolResult(preview: String(repeating: "result line\n", count: 12), truncated: false)])
            let view = AgentMessageView(message: message, model: model, promptActionsAvailable: false, isCompact: true,
                                        artifactHostID: threadID.hostID, artifactSessionID: nil)
                .environment(\.agentBlockDisclosures, disclosures)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 600, height: 2_000)).height
        }
        XCTAssertGreaterThan(height(["tools#0"]), height([]) + 60)
        XCTAssertEqual(height(["tools#1"]), height([]), accuracy: 0.5)
    }

    func testRemountDoesNotRestartShortTranscriptPaging() throws {
        let model = try makeModel(messageCount: 1)
        let threadID = try XCTUnwrap(model.selectedThreadID)
        let store = AgentThreadPresentationStore()
        var held = AgentThreadPresentationState()
        held.positionedThread = threadID
        held.windowAtLiveHead = true
        held.requestedCursor = "before"
        held.historyDemand = "before"
        held.automaticPages = 4
        held.fillPages = 3
        seed(held, for: threadID, in: store)
        var requests = 0
        model.onAction = {
            switch $0 {
            case .requestOlderPage, .fillOlderPage, .requestNewerPage, .retainBridgedRows:
                requests += 1
            default: break
            }
        }
        let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
        let window = try mount(controller)
        defer { unmount(window) }
        settle(controller)
        controller.rootView = Host(model: model, store: store, wide: true)
        settle(controller)
        XCTAssertEqual(requests, 0, "layout is not a fresh history gesture")
    }

    func testRootKeepsVisibilityAndRefreshTaskAcrossTheColumnSwap() throws {
        let model = try makeModel(messageCount: 1)
        model.pendingNarrowThreadNavigation = try XCTUnwrap(model.selectedThreadID)
        var refreshes: [TimeInterval] = []
        var visibility: [Bool] = []
        model.onAction = {
            if case .refreshTranscript = $0 { refreshes.append(ProcessInfo.processInfo.systemUptime) }
            if case .detailVisibility(_, let visible, _) = $0 { visibility.append(visible) }
        }
        let controller = UIHostingController(rootView: RootHost(model: model, wide: false))
        let window = try mount(controller)
        defer { unmount(window) }
        settle(controller)
        XCTAssertFalse(refreshes.isEmpty)
        XCTAssertEqual(visibility, [true])
        controller.rootView = RootHost(model: model, wide: true)
        settle(controller)
        controller.rootView = RootHost(model: model, wide: false)
        settle(controller)
        for (earlier, later) in zip(refreshes, refreshes.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, 2.9, "the same root-owned task keeps its original poll deadline")
        }
        XCTAssertEqual(visibility, [true], "rotation must not cancel an in-flight history read")
    }

    func testAccessibilityTypeLeavesTheLaptopViewerItsTranscript() throws {
        // Wrapped at accessibility sizes, the header's metadata chips once left
        // the transcript above a laptop fold about 10 pt. The chips now live
        // behind ⋯ → info, so the viewer's header carries none at any size.
        var heights: [DynamicTypeSize: CGFloat] = [:]
        var chipLines: [DynamicTypeSize: UIScrollView] = [:]
        for size in [DynamicTypeSize.large, .accessibility3] {
            let model = try makeModel(messageCount: 40, metadata: true)
            let controller = UIHostingController(rootView: LaptopViewerHost(model: model, typeSize: size))
            let window = try mount(controller)
            defer { unmount(window) }
            for _ in 0..<3 { settle(controller) }
            heights[size] = try transcriptScroll(in: controller.view).bounds.height
            chipLines[size] = chipLine(in: controller.view)
        }
        let standard = try XCTUnwrap(heights[.large]), largest = try XCTUnwrap(heights[.accessibility3])
        XCTAssertGreaterThan(standard, 180, "the standard size reads \(standard) pt")
        XCTAssertGreaterThan(largest, 140, "accessibility3 reads \(largest) pt of 300 against \(standard) pt at the standard size")
        XCTAssertNil(chipLines[.large], "the standard size shows no metadata chips above the transcript")
        XCTAssertNil(chipLines[.accessibility3], "accessibility3 shows no metadata chips above the transcript")
    }

    func testFocusedComposerAndModelOwnedDraftSurviveOnlyForTheSameThread() throws {
        let model = try makeModel(messageCount: 1)
        let threadID = try XCTUnwrap(model.selectedThreadID)
        let store = AgentThreadPresentationStore()
        model.setDraft("unfinished draft\nsecond line", for: threadID)
        let controller = UIHostingController(rootView: Host(model: model, store: store, wide: false))
        let window = try mount(controller)
        defer { unmount(window) }
        settle(controller)
        let original = try composer(in: controller.view)
        XCTAssertTrue(original.becomeFirstResponder())
        settle(controller)
        XCTAssertEqual(model.keyboardFocus, .composer)
        controller.rootView = Host(model: model, store: store, wide: true)
        settle(controller)
        let replacement = try composer(in: controller.view)
        XCTAssertFalse(original === replacement, "exercise the container remount")
        XCTAssertTrue(replacement.isFirstResponder)
        XCTAssertEqual(replacement.text, "unfinished draft\nsecond line")
        XCTAssertEqual(model.draftBinding(for: threadID), replacement.text)
        XCTAssertEqual(model.keyboardFocus, .composer)
        XCTAssertTrue(replacement.resignFirstResponder())
        settle(controller)
        controller.rootView = Host(model: model, store: store, wide: false)
        settle(controller)
        XCTAssertFalse(try composer(in: controller.view).isFirstResponder, "an unfocused composer must not open a keyboard on rotation")
    }

    // Match the two structural locations in the root: a pushed narrow detail
    // and a wide HStack child. The real detail, composer and transcript run.
    private struct Host: View {
        let model: AgentCenterV2PresentationModel
        let store: AgentThreadPresentationStore
        let wide: Bool
        var height: CGFloat = 700
        var shown = true
        var card: CardBox?

        var body: some View {
            Group {
                if !shown {
                    Color.clear
                } else if wide {
                    HStack(spacing: 0) {
                        Color.clear.frame(width: 300)
                        AgentThreadDetailView(model: model, isCompact: false)
                    }
                } else {
                    NavigationStack {
                        AgentThreadDetailView(model: model, isCompact: true)
                    }
                }
            }
            .environment(store)
            .onPreferenceChange(AgentPromptCardPreference.self) { card?.frame = $0?.frame }
            .frame(width: wide ? 940 : 600, height: height)
        }
    }

    private final class CardBox { var frame: CGRect? }

    /// The viewer above a laptop-folded Duo's fold, at an iPhone's width.
    private struct LaptopViewerHost: View {
        let model: AgentCenterV2PresentationModel
        let typeSize: DynamicTypeSize

        var body: some View {
            AgentThreadDetailView(model: model, isCompact: true, isLaptopViewer: true)
                .environment(AgentThreadPresentationStore())
                .dynamicTypeSize(typeSize)
                .frame(width: 402, height: 300)
        }
    }

    private struct RootHost: View {
        let model: AgentCenterV2PresentationModel
        let wide: Bool

        var body: some View {
            AgentCenterV2RootView(model: model, includesNavigationSidebar: false) { EmptyView() }
                .frame(width: wide ? 940 : 600, height: 700)
        }
    }

    private func makeModel(messageCount: Int, atLiveHead: Bool = true, tallIndex: Int? = nil,
                           prompt: AgentActionPrompt? = nil, metadata: Bool = false) throws -> AgentCenterV2PresentationModel {
        let model = AgentCenterV2PresentationModel()
        let id = AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "presentation")!
        var summary = AgentThreadSummary(id: id, providerName: "claude", status: prompt == nil ? .idle : .waitingForInput,
            availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true))
        if metadata {
            // Every chip the header shows, as a busy thread has them.
            summary.model = "opus"
            summary.permissionMode = .plan
            summary.projectBasename = "tessera"
            summary.branch = "fix/files-flicker"
            summary.context = .init(percentUsed: 62)
            summary.cost = .init(totalCost: Decimal(string: "1.24"))
        }
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1,
            incarnation: AgentIncarnationToken("presentation")!, transport: .sshTmux, tmuxSession: "test",
            windowID: "1", paneID: "1", agentPID: 42, capabilities: [.observe, .send, .tmux])
        let window = try JSONDecoder().decode(AgentIngestionWindowSnapshot.self, from: Data(#"""
            {"version":1,"epoch":"e","viewportSegmentIDs":["s"],"headSegmentID":"s",
             "before":"before","after":"after","hasOlder":true,"hasNewer":false,"atLiveHead":\#(atLiveHead),
             "transition":"bootstrap","retainsOutgoing":false,"olderPageFits":\#(atLiveHead)}
            """#.utf8))
        let messages = (0..<messageCount).map { index in
            AgentMessage(recordID: "m\(index)", role: .assistant, displayTime: nil,
                blocks: [.text("message \(index) · " + String(repeating: "retained prose ", count: index == tallIndex ? 900 : 8))])
        } + [AgentMessage(recordID: "tools", role: .assistant, displayTime: nil,
                          blocks: [.toolCall(name: "Read", preview: "test.swift")])]
          + (prompt.map { [AgentMessage(recordID: "question", role: .assistant, displayTime: nil, blocks: [.actionPrompt($0)])] } ?? [])
        model.apply(list: .init(threads: [summary]))
        model.apply(thread: .init(summary: summary, messages: messages, cursor: "before", hasMore: true,
                                  binding: binding, ingestionWindow: window))
        return model
    }

    private func question(options count: Int) -> AgentActionPrompt {
        AgentActionPrompt(title: "Features", options: (1...count).map {
            .init(id: "\($0)", label: "Option \($0)", detail: "What option \($0) ships.")
        }, token: AgentActionToken("landing-\(count)")!, kind: .question, question: "Which ship first?",
           controls: [.init(kind: .cancel, label: "Cancel")], isBlocking: true)
    }

    private func seed(_ state: AgentThreadPresentationState, for thread: AgentThreadID, in store: AgentThreadPresentationStore) {
        let owner = UUID()
        _ = store.mountReader(for: thread, owner: owner, snapshot: { state })
        store.unmountReader(for: thread, owner: owner)
    }

    private func maximumOffset(_ scroll: UIScrollView) -> CGFloat {
        scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
    }

    private func transcriptScroll(in view: UIView) throws -> UIScrollView {
        func scrollViews(in view: UIView) -> [UIScrollView] {
            let own = (view as? UIScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap { scrollViews(in: $0) }
        }
        let scrolls = scrollViews(in: view).filter { !($0 is UITextView) }
        if let transcript = scrolls.first(where: { $0.accessibilityIdentifier == "agent-center-v2-transcript" }) {
            return transcript
        }
        // SwiftUI may expose the identifier only through its accessibility
        // tree. Fall back to vertical content, excluding the header's
        // horizontal chip line; the render budget need not fill two screens.
        let vertical = scrolls.filter {
            $0.bounds.height > 0 && $0.contentSize.height > $0.bounds.height
                && $0.contentSize.width <= $0.bounds.width + 1
        }
        return try XCTUnwrap(vertical.max { $0.contentSize.height < $1.contentSize.height },
                             "the transcript must expose its identifier or vertically scrollable content")
    }

    /// The header's sideways chip scroller: the scroll view laid out wider than tall.
    private func chipLine(in view: UIView) -> UIScrollView? {
        // A one-line native transcript paragraph is a text view, not a chip line.
        if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.contentSize.width > scroll.contentSize.height { return scroll }
        return view.subviews.lazy.compactMap(chipLine).first
    }

    private func composer(in view: UIView) throws -> AgentComposerTextView.ComposerTextView {
        func find(_ view: UIView) -> AgentComposerTextView.ComposerTextView? {
            if let composer = view as? AgentComposerTextView.ComposerTextView { return composer }
            return view.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(view))
    }

    private func mount<Content: View>(_ controller: UIHostingController<Content>) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 940, height: 700)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return window
    }

    private func unmount(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func settle(_ controller: UIViewController) {
        for _ in 0..<8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }
    }

    /// iOS 26 can apply a hosting controller's new root view more than a
    /// settle late. Wait until the transcript has actually left or arrived:
    /// a transcript still on screen reads rows appended to a "hidden" thread
    /// as their live reader would.
    private func settle(_ controller: UIViewController, transcriptShown: Bool) {
        func scrolls(_ view: UIView) -> Bool {
            (view is UIScrollView && !(view is UITextView)) || view.subviews.contains { scrolls($0) }
        }
        let deadline = Date().addingTimeInterval(5)
        repeat { settle(controller) } while scrolls(controller.view) != transcriptShown && Date() < deadline
        XCTAssertEqual(scrolls(controller.view), transcriptShown, transcriptShown ? "the transcript never appeared" : "the transcript never left")
    }
}
