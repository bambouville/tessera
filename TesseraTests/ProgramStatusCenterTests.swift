import XCTest
import SwiftUI
import UIKit
import TesseraCore
import TmuxControl
import TmuxControlCore
@testable import Tessera

@MainActor
final class ProgramStatusCenterTests: XCTestCase {
    private let sessionID = UUID(uuidString: "0501F000-0000-4000-8000-000000000001")!

    /// A raw SSH controller whose terminal reported `bodies`, in order.
    private func rawController(_ bodies: [String]) -> TmuxController {
        let controller = TmuxController(controlPath: .inline)
        controller.programStatusEnabled = true
        controller.feedTerminal = { _ in }
        for body in bodies { controller.ingest(Array("\u{1B}]7501;\(body)\u{7}".utf8)) }
        return controller
    }

    private func rawSnapshot(_ bodies: [String]) -> ProgramStatusTerminalSnapshot? {
        rawController(bodies).programStatus.terminal(.raw)
    }

    func testAgentOnlyAttentionRequiresTheBoundProvidersCurrentRoot() throws {
        for report in ["state=blocked:app=deploy", "state=blocked:app=codex", "state=blocked:app=claude:id=tool", "state=blocked"] {
            let program = rawSnapshot([report])
            XCTAssertEqual(program?.attention, .needsInput(nil))
            XCTAssertNil(ChromeAttentionMerge.agentAttention(agentNeedsInput: false, agentUnreadCompletion: false,
                program: program, provider: "claude"), report)
            XCTAssertEqual(ChromeAttentionMerge.agentAttention(agentNeedsInput: true, agentUnreadCompletion: false,
                program: program, provider: "claude"), .needsInput(nil), "fallback agent input survives")
        }
        let program = rawSnapshot(["state=working:app=claude", "state=blocked:app=deploy:id=tool"])
        XCTAssertNil(ChromeAttentionMerge.agentAttention(agentNeedsInput: true, agentUnreadCompletion: false,
            program: program, provider: "claude"), "an unrelated child cannot override the working root")
        XCTAssertEqual(ChromeAttentionMerge.agentAttention(agentNeedsInput: false, agentUnreadCompletion: false,
            program: rawSnapshot(["state=blocked:kind=permission:app=claude"]), provider: "claude"), .needsInput(.permission))
        XCTAssertNil(ChromeAttentionMerge.agentAttention(agentNeedsInput: false, agentUnreadCompletion: false,
            program: rawSnapshot(["state=blocked:app=claude"]), provider: nil))
        var historical = ProgramStatusMonitor(answersQueries: false)
        _ = historical.feed(Array("\u{1b}]7501;state=blocked:app=claude\u{7}".utf8)[...], terminal: .raw)
        historical.markAllHistorical()
        XCTAssertNil(ChromeAttentionMerge.agentAttention(agentNeedsInput: false, agentUnreadCompletion: false,
            program: historical.snapshot().terminal(.raw), provider: "claude"))
    }

    func testNativeLiveStateOwnsTheAgentCue() {
        // A late fallback completion while the agent reports work is stale.
        XCTAssertNil(ChromeAttentionMerge.attention(
            agentNeedsInput: false, agentUnreadCompletion: true,
            program: rawSnapshot(["state=working"])
        ))
        XCTAssertEqual(ChromeAttentionMerge.attention(
            agentNeedsInput: true, agentUnreadCompletion: false,
            program: rawSnapshot(["state=blocked:kind=permission"])
        ), .needsInput(.permission))
        // Otherwise the higher-precedence verdict wins.
        XCTAssertEqual(ChromeAttentionMerge.attention(
            agentNeedsInput: false, agentUnreadCompletion: true,
            program: rawSnapshot(["state=error"])
        ), .failed)
        XCTAssertEqual(ChromeAttentionMerge.attention(
            agentNeedsInput: true, agentUnreadCompletion: false,
            program: rawSnapshot(["state=done"])
        ), .needsInput(nil))
        XCTAssertEqual(ChromeAttentionMerge.attention(
            agentNeedsInput: false, agentUnreadCompletion: true, program: nil
        ), .finished)
        XCTAssertNil(ChromeAttentionMerge.attention(
            agentNeedsInput: false, agentUnreadCompletion: false,
            program: rawSnapshot(["state=idle"])
        ))
    }

    func testPaneChipLiveReportsAgreeWithChromeMergeAfterRetainedResults() {
        for event in ["Stop", "StopFailure"] {
            for program in ["blocked", "working", "error", "done", nil] {
                let merged = ChromeAttentionMerge.attention(agentNeedsInput: false,
                    agentUnreadCompletion: false, program: program.flatMap { rawSnapshot(["state=\($0):app=claude"]) })
                let tone: String? = switch merged?.tone {
                case .needsInput?: "waiting"
                case .failed?: "failed"
                case .finished?: "finished"
                case nil: nil
                }
                let chip = PaneThreadChip.project(.init(status: event == "Stop" ? "idle" : "unavailable",
                    lifecycleEvents: [event], programState: program, ownTone: tone,
                    waiting: 1, failed: 1, finished: 1))
                if program == "blocked" { XCTAssertEqual(chip.state, "needsYou") }
                if program == "working" { XCTAssertEqual(chip.state, "working") }
                XCTAssertEqual(chip.waiting, tone == "waiting" ? 0 : 1)
                XCTAssertEqual(chip.failed, tone == "failed" ? 0 : 1)
                XCTAssertEqual(chip.finished, tone == "finished" ? 0 : 1)
            }
        }
    }

    func testPaneThreadCountGlyphAccessibilitySummaryUsesWordsInPolicyOrder() {
        let chip = PaneThreadChip.project(.init(status: "working", waiting: 1, failed: 2, finished: 3))
        XCTAssertEqual(PaneThreadGlyph.countSummary(chip.countGlyphs), "1 waiting, 2 failed, 3 finished")
        XCTAssertEqual(PaneThreadGlyph.countSummary(PaneThreadChip.project(.init()).countGlyphs), "")
        XCTAssertEqual(PaneThreadGlyph.countSummary(PaneThreadChip.project(.init(finished: 1)).countGlyphs), "1 finished")
        XCTAssertEqual(PaneThreadGlyph.countSummary(PaneThreadChip.project(.init(status: "working", waiting: 1, compact: true)).countGlyphs), "")
    }

    func testPaneHeaderStopsBreathingWhileRetainedHiddenOrAppInactive() async throws {
        let phase = AppPhase()
        let programs = ProgramStatusCenter()
        let thread = AgentCenterV2Coordinator.PaneThread(
            threadID: AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "header")!,
            binding: AgentTerminalBinding(liveSessionID: sessionID, carrierGeneration: 1,
                incarnation: AgentIncarnationToken("header")!, transport: .sshTmux,
                paneID: "1", capabilities: []),
            title: "working", provider: "claude", status: .working, attention: .none,
            lifecycleEvents: ["UserPromptSubmit"])
        func content(visible: Bool, reduced: Bool) -> AnyView {
            AnyView(PaneHeaderView(title: "pane", isFocused: true, height: 24,
                chrome: DesignTokens.make(mode: .dark, accent: .blue), onClose: {},
                agent: thread, sessionIsActive: visible)
                .frame(width: 300, height: 24)
                .opacity(visible ? 1 : 0)
                .environment(programs).environment(phase)
                .environment(\.paneThreadReduceMotionOverride, reduced))
        }
        let host = UIHostingController(rootView: content(visible: true, reduced: false))
        // A scene-less window never renders, so Core Animation would not keep
        // the breathing animation; attach to the test host's scene like other
        // view tests.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 100)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func glyph(in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == "pane-thread-glyph" { return view }
            return view.subviews.lazy.compactMap { glyph(in: $0) }.first
        }
        for reduced in [false, true] {
            for appActive in [true, false] {
                phase.update(appActive ? .active : .inactive)
                // Keep the native view mounted while the session loses visibility,
                // then show it again to prove breathing resumes only when allowed.
                for visible in [true, false, true] {
                    host.rootView = content(visible: visible, reduced: reduced)
                    let expected = visible && appActive && !reduced
                    var matched = false
                    var seen = "no glyph"
                    for _ in 0..<50 {
                        host.view.layoutIfNeeded()
                        if let native = glyph(in: host.view), let image = native.viewWithTag(1) {
                            matched = (image.layer.animation(forKey: "pane-working") != nil) == expected
                                && native.viewWithTag(2)?.isHidden == !reduced
                                && (expected || image.layer.opacity == 1)
                            seen = "animations=\(image.layer.animationKeys() ?? []) dotsHidden=\(String(describing: native.viewWithTag(2)?.isHidden)) "
                                + "opacity=\(image.layer.opacity) label=\(native.accessibilityLabel ?? "nil") window=\(native.window != nil)"
                            if matched { break }
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    XCTAssertTrue(matched, "visible=\(visible), appActive=\(appActive), reduced=\(reduced): \(seen)")
                    let native = try XCTUnwrap(glyph(in: host.view))
                    XCTAssertEqual(native.viewWithTag(2)?.isHidden, !reduced)
                    if !expected { XCTAssertEqual(native.viewWithTag(1)?.layer.opacity, 1) }
                }
            }
        }
    }

    func testGenericProgramsCountWithoutAgentCenter() {
        let center = ProgramStatusCenter()
        let agents = AgentCenterV2Coordinator()
        let controller = rawController(["state=blocked:kind=question:app=deploy"])
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)

        var counts = center.counts(agentCenter: agents)
        XCTAssertEqual(counts.needsInput, 1)
        XCTAssertEqual(center.counts(agentCenter: agents, agentsOnly: true).needsInput, 0)
        XCTAssertEqual(counts.tone, .needsInput)
        XCTAssertEqual(ProgramStatusWords.countSummary(counts), "1 needs input")
        XCTAssertEqual(ProgramStatusWords.countSummary(counts, specificKinds: true), "1 needs an answer")
        XCTAssertEqual(center.programItems(agentCenter: agents).map(\.entry.app), ["deploy"])

        controller.ingest(Array("\u{1B}]7501;state=error\u{7}".utf8))
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        counts = center.counts(agentCenter: agents)
        XCTAssertEqual(ProgramStatusWords.countSummary(counts), "1 failed")
        XCTAssertEqual(counts.tone, .failed)

        center.remove(sessionID: sessionID)
        XCTAssertEqual(center.counts(agentCenter: agents).total, 0)
    }

    func testPresentingATerminalChecksItsResultOnlyWhileTheAppIsActive() {
        let center = ProgramStatusCenter()
        let controller = rawController(["state=done:app=cargo"])
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)

        center.setApplicationActive(false)
        center.setPresented(sessionID: sessionID, terminals: [.raw])
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .finished)

        center.setApplicationActive(true)
        XCTAssertNil(controller.programStatus.terminal(.raw)?.attention)

        // A blocked record is never checked, even while presented.
        controller.ingest(Array("\u{1B}]7501;state=blocked\u{7}".utf8))
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .needsInput(nil))
        // A new result while presented is checked as it arrives.
        controller.ingest(Array("\u{1B}]7501;state=done\u{7}".utf8))
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        XCTAssertNil(controller.programStatus.terminal(.raw)?.attention)
    }

    func testCoveredResultsStayUnreadUntilBothVisibilityGatesOpen() {
        let center = ProgramStatusCenter()
        let controller = rawController(["state=error"])
        center.setApplicationObscured(true)
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        center.setPresented(sessionID: sessionID, terminals: [.raw])
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .failed)

        // Foregrounding while locked or under a cover cannot check it.
        center.setApplicationActive(false)
        center.setApplicationActive(true)
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .failed)
        // Uncovering in the background also cannot check it.
        center.setApplicationActive(false)
        center.setApplicationObscured(false)
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .failed)
        center.setApplicationActive(true)
        XCTAssertNil(controller.programStatus.terminal(.raw)?.attention)

        center.setApplicationObscured(true)
        controller.ingest(Array("\u{1B}]7501;state=working\u{7}\u{1B}]7501;state=done\u{7}".utf8))
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .finished)
        center.setApplicationObscured(false)
        XCTAssertNil(controller.programStatus.terminal(.raw)?.attention)
    }

    func testIndependentSessionCoversMustAllDismissBeforeChecking() {
        let center = ProgramStatusCenter()
        let controller = rawController(["state=error"])
        let first = UUID(), second = UUID()
        center.setSessionObscured(true, sessionID: sessionID, source: first)
        center.setSessionObscured(true, sessionID: sessionID, source: second)
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        center.setPresented(sessionID: sessionID, terminals: [.raw])
        center.setSessionObscured(false, sessionID: sessionID, source: first)
        center.setApplicationObscured(false)
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .failed)
        center.setSessionObscured(false, sessionID: sessionID, source: second)
        XCTAssertNil(controller.programStatus.terminal(.raw)?.attention)
    }

    func testSessionCoverPresentsNothingAndChecksTheResultWhenUncovered() {
        let center = ProgramStatusCenter()
        let controller = rawController(["state=done"])
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        center.setPresented(sessionID: sessionID, terminals: ProgramStatusCenter.presentedTerminals(
            isActive: true, isObscured: true, tmux: controller, gridWindow: nil
        ))
        XCTAssertEqual(controller.programStatus.terminal(.raw)?.attention, .finished)
        center.setPresented(sessionID: sessionID, terminals: ProgramStatusCenter.presentedTerminals(
            isActive: true, isObscured: false, tmux: controller, gridWindow: nil
        ))
        XCTAssertNil(controller.programStatus.terminal(.raw)?.attention)
    }

    func testNativeAttentionOnAnAgentWithoutFallbackAttentionHasARow() throws {
        let center = ProgramStatusCenter()
        for body in ["state=blocked:kind=permission", "state=error", "state=done"] {
            center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: rawController([body]))
            let items = center.programItems { id, pane in
                XCTAssertEqual(id, self.sessionID)
                XCTAssertNil(pane)
                return (needsInput: false, unreadCompletion: false)
            }
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(items.count, 1)
            XCTAssertTrue(item.hasAgent)
            XCTAssertEqual(item.attention, center.terminal(sessionID: sessionID, key: .raw)?.attention)
            XCTAssertTrue(center.programItems { _, _ in (true, false) }.isEmpty)
            XCTAssertTrue(center.programItems { _, _ in (false, true) }.isEmpty)
            XCTAssertEqual(center.programItems { _, _ in nil }.first?.hasAgent, false)
        }
    }

    func testMergedStatusWordsPreferFallbackInputToNativeError() throws {
        let program = try XCTUnwrap(rawSnapshot(["state=error:app=deploy"]))
        let words = try XCTUnwrap(ChromeStatusWords(ChromeTerminalAttention(
            windowID: 1, paneID: 10, hasAgent: true,
            attention: ChromeAttentionMerge.attention(
                agentNeedsInput: true, agentUnreadCompletion: false, program: program
            ), program: program
        )))
        XCTAssertEqual(words.text, "Needs input")
        XCTAssertEqual(words.tone, .needsInput)
        XCTAssertEqual(words.app, "deploy")
    }

    func testInlinePresentationWaitsForRenderingWhileSideChannelUsesFocus() {
        for path in [TmuxController.ControlPath.inline, .sideChannel] {
            let controller = TmuxController(controlPath: path)
            controller.feedTerminal = { _ in }
            controller.sendBytes = { _ in }
            controller.ingest(Array("\u{1B}P1000p%begin 0 1 0\r\n%end 0 1 0\r\n".utf8))
            let lastCommand = path == .inline ? 8 : 7
            for command in 2...lastCommand {
                controller.ingest(Array("%begin 0 \(command) 1\r\n%end 0 \(command) 1\r\n".utf8))
            }
            controller.ingest(Array("%window-add @1\r\n".utf8))
            // Drain the details query without metadata to retain a provisional pane.
            controller.ingest(Array("%begin 0 50 1\r\n%end 0 50 1\r\n".utf8))
            controller.ingest(Array("%window-pane-changed @1 %10\r\n".utf8))
            XCTAssertEqual(controller.activePaneId, PaneId(10))
            XCTAssertNil(controller.renderedPaneId)
            XCTAssertEqual(ProgramStatusCenter.presentedTerminals(
                isActive: true, tmux: controller, gridWindow: nil
            ), path == .inline ? [] : [.pane(PaneId(10))])

            let grid = TmuxController.WindowInfo(id: WindowId(1), panes: [
                .init(id: PaneId(10), isActive: true), .init(id: PaneId(11))
            ])
            XCTAssertEqual(ProgramStatusCenter.presentedTerminals(
                isActive: true, tmux: controller, gridWindow: grid
            ), [.pane(PaneId(10)), .pane(PaneId(11))])
            XCTAssertTrue(ProgramStatusCenter.presentedTerminals(
                isActive: true, isObscured: true, tmux: controller, gridWindow: grid
            ).isEmpty)
            XCTAssertTrue(ProgramStatusCenter.presentedTerminals(
                isActive: false, tmux: controller, gridWindow: grid
            ).isEmpty)
        }
    }

    func testPendingInlinePaneKeepsItsResultUnreadUntilItIsRendered() {
        let controller = TmuxController(controlPath: .inline)
        controller.programStatusEnabled = true
        controller.feedTerminal = { _ in }
        controller.sendBytes = { _ in }
        controller.ingest(Array("\u{1B}P1000p%begin 0 1 0\r\n%end 0 1 0\r\n".utf8))
        for command in 2...8 {
            controller.ingest(Array("%begin 0 \(command) 1\r\n%end 0 \(command) 1\r\n".utf8))
        }
        controller.ingest(Array("%window-add @1\r\n".utf8))
        // Drain the details query without metadata to retain a provisional pane.
        controller.ingest(Array("%begin 0 50 1\r\n%end 0 50 1\r\n".utf8))
        controller.ingest(Array("%output %10 boot\r\n".utf8))
        XCTAssertEqual(controller.renderedPaneId, PaneId(10))
        controller.ingest(Array("%window-pane-changed @1 %11\r\n".utf8))
        controller.ingest(Array("%output %11 \\033]7501;state=error\\007\r\n".utf8))
        XCTAssertEqual(controller.activePaneId, PaneId(11))
        XCTAssertNotEqual(controller.renderedPaneId, PaneId(11))

        let center = ProgramStatusCenter()
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        center.setPresented(sessionID: sessionID, terminals: ProgramStatusCenter.presentedTerminals(
            isActive: true, tmux: controller, gridWindow: nil
        ))
        XCTAssertEqual(controller.programStatus.terminal(.pane(PaneId(11)))?.attention, .failed)
    }

    func testOpeningARowReprovesItsTerminal() {
        let center = ProgramStatusCenter()
        let agents = AgentCenterV2Coordinator()
        var opened: [UUID] = []
        center.onOpenTerminal = { sessionID, _, _ in opened.append(sessionID) }
        let controller = rawController(["state=blocked"])
        center.publish(sessionID: sessionID, hostLabel: "devbox", tmux: controller)
        let item = try! XCTUnwrap(center.programItems(agentCenter: agents).first)

        center.open(item)
        XCTAssertEqual(opened, [sessionID])

        center.remove(sessionID: sessionID)
        center.open(item)
        XCTAssertEqual(opened, [sessionID])
    }

    func testOffscreenProgramFailureHasProgramStatusWordsAndFailureTone() throws {
        let center = ProgramStatusCenter()
        let agents = AgentCenterV2Coordinator()
        center.publish(sessionID: sessionID, hostLabel: "buildbox", tmux: rawController(["state=error:app=build"]))

        let counts = center.counts(agentCenter: agents)
        let chip = try XCTUnwrap(ProgramStatusWords.regularProgramChip(counts, hasAgentAttention: false))
        XCTAssertEqual(chip.title, "Program Status")
        XCTAssertEqual(chip.summary, "1 failed")
        XCTAssertEqual(chip.tone, .failed)
        XCTAssertNil(ProgramStatusWords.regularProgramChip(counts, hasAgentAttention: true))
        XCTAssertNil(ProgramStatusWords.regularProgramChip(ChromeAttentionCounts(), hasAgentAttention: false))
    }

    func testWordsAndNames() throws {
        let entry = try XCTUnwrap(rawSnapshot(["state=working:app=cargo:progress=42"])?.primaryEntry)
        XCTAssertEqual(ProgramStatusWords.line(entry), "cargo · Working · 42%")
        XCTAssertEqual(ProgramStatusWords.name(entry, windowName: "build"), "cargo")
        let titled = try XCTUnwrap(rawSnapshot(["state=blocked:kind=auth:title=ZGVwbG95IHByb2Q="])?.primaryEntry)
        XCTAssertEqual(ProgramStatusWords.name(titled, windowName: "build"), "deploy prod")
        XCTAssertEqual(ProgramStatusWords.line(titled), "Sign-in needed")
        let bare = try XCTUnwrap(rawSnapshot(["state=idle"])?.primaryEntry)
        XCTAssertEqual(ProgramStatusWords.name(bare, windowName: nil), "Program")
        XCTAssertEqual(ProgramStatusWords.state(bare), "Ready")

        var counts = ChromeAttentionCounts()
        counts.add(.needsInput(.permission))
        counts.add(.needsInput(.permission))
        counts.add(.finished)
        XCTAssertEqual(ProgramStatusWords.countSummary(counts, specificKinds: true), "2 need approval · 1 finished")
        counts.add(.needsInput(nil))
        XCTAssertEqual(ProgramStatusWords.countSummary(counts, specificKinds: true), "3 need input · 1 finished")
    }
}

@MainActor
final class AgentThreadTitleStatusTests: XCTestCase {
    private func entry(_ body: String, historical: Bool = false) throws -> ProgramStatusEntry {
        var monitor = ProgramStatusMonitor(answersQueries: false)
        monitor.isEnabled = true
        _ = monitor.feed(Array("\u{1b}]7501;\(body)\u{7}".utf8)[...], terminal: .raw)
        if historical { monitor.markAllHistorical() }
        return try XCTUnwrap(monitor.snapshot().terminal(.raw)?.primaryEntry)
    }

    func testCurrentOscOwnsWordToneAndProgress() throws {
        let cases: [(String, AgentThreadTitleStatus.Word, String, AgentThreadTitleStatus.Tone)] = [
            ("idle", .ready, "Ready", .muted), ("working", .working, "Working", .green),
            ("blocked", .needsInput, "Needs input", .amber), ("blocked:kind=permission", .needsApproval, "Needs approval", .amber),
            ("blocked:kind=question", .needsAnswer, "Needs an answer", .amber), ("blocked:kind=auth", .signInNeeded, "Sign-in needed", .amber),
            ("done", .finished, "Finished", .green), ("error", .failed, "Failed", .red),
        ]
        for (state, key, word, tone) in cases {
            let report = try entry("state=\(state):progress=40")
            let result = AgentThreadTitleStatus.resolve(program: report, enabled: true, status: .idle, attention: .needsYou)
            XCTAssertEqual(result.word, key)
            XCTAssertEqual(result.localizedWord, word)
            XCTAssertEqual(result.tone, tone)
            XCTAssertEqual(result.progress, report.progress)
            XCTAssertEqual(result.text, [word, ProgramStatusWords.progress(report)].compactMap { $0 }.joined(separator: " "))
        }
    }

    func testHistoricalDisabledAndUnboundUseFallbackWithoutProgress() throws {
        let current = try entry("state=blocked:kind=permission:progress=40")
        let historical = try entry("state=working:progress=40", historical: true)
        for (program, enabled) in [(historical, true), (current, false)] {
            let result = AgentThreadTitleStatus.resolve(program: program, enabled: enabled, status: .working, attention: .none)
            XCTAssertEqual(result.word, .working)
            XCTAssertEqual(result.tone, .green)
            XCTAssertNil(result.progress)
        }
        XCTAssertEqual(AgentThreadTitleStatus.resolve(program: nil, enabled: true, status: .idle, attention: .none).word, .ready)
    }

    /// After a reconnect the root record is historical; a child's fresh report
    /// must still reach the title instead of falling back.
    func testFreshChildReportOutranksAHistoricalRoot() throws {
        var monitor = ProgramStatusMonitor(answersQueries: false)
        monitor.isEnabled = true
        _ = monitor.feed(Array("\u{1b}]7501;state=done\u{7}".utf8)[...], terminal: .raw)
        monitor.markAllHistorical()
        XCTAssertNil(AgentThreadTitleStatus.currentEntry(monitor.snapshot().terminal(.raw)))
        _ = monitor.feed(Array("\u{1b}]7501;state=working:id=job:progress=40\u{7}".utf8)[...], terminal: .raw)
        let terminal = try XCTUnwrap(monitor.snapshot().terminal(.raw))
        XCTAssertEqual(terminal.primaryEntry?.isHistorical, true, "the shared primary still names the stale root")
        let current = try XCTUnwrap(AgentThreadTitleStatus.currentEntry(terminal))
        XCTAssertEqual(current.idPath, ["job"])
        let result = AgentThreadTitleStatus.resolve(program: current, enabled: true, status: .idle, attention: .none)
        XCTAssertEqual(result.word, .working)
        XCTAssertEqual(result.progress, 40)
        _ = monitor.feed(Array("\u{1b}]7501;state=blocked:kind=question\u{7}".utf8)[...], terminal: .raw)
        XCTAssertEqual(AgentThreadTitleStatus.currentEntry(monitor.snapshot().terminal(.raw))?.idPath, [], "a fresh root wins again")
    }

    func testEveryFallbackAndNeedsYouOverridesIdle() {
        let cases: [(TesseraCore.AgentStatus, AgentThreadTitleStatus.Word, AgentThreadTitleStatus.Tone)] = [
            (.working, .working, .green), (.waitingForInput, .needsInput, .amber),
            (.finished, .finished, .green), (.idle, .ready, .muted), (.unavailable, .unavailable, .muted),
        ]
        for (state, word, tone) in cases {
            let result = AgentThreadTitleStatus.resolve(program: nil, enabled: true, status: state, attention: .none)
            XCTAssertEqual(result.word, word)
            XCTAssertEqual(result.tone, tone)
            XCTAssertNil(result.progress)
        }
        XCTAssertEqual(AgentThreadTitleStatus.resolve(program: nil, enabled: true, status: .idle, attention: .needsYou).word, .needsInput)
    }

    func testTerminalKeyCoversAllTransportsAndNeverTreatsMalformedPaneAsRaw() {
        func binding(_ transport: AgentTransportKind, _ pane: String?) -> AgentTerminalBinding {
            .init(liveSessionID: UUID(), carrierGeneration: 1, incarnation: AgentIncarnationToken("title")!,
                  transport: transport, paneID: pane, capabilities: [.observe])
        }
        for transport in [AgentTransportKind.ssh, .mosh] {
            XCTAssertEqual(AgentThreadTitleStatus.terminalKey(binding(transport, nil)), .raw)
        }
        for transport in [AgentTransportKind.sshTmux, .moshTmux] {
            for pane in ["%7", "7"] {
                XCTAssertEqual(AgentThreadTitleStatus.terminalKey(binding(transport, pane)), .pane(PaneId(7)))
            }
            for pane in [nil, "", "%", "%-1", "@7", "%1.5", "%999999999999999999999999999"] {
                XCTAssertNil(AgentThreadTitleStatus.terminalKey(binding(transport, pane)))
            }
        }
    }
}
