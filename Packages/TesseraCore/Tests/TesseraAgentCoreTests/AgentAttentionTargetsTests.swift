import XCTest
@testable import TesseraAgentCore

final class AgentAttentionTargetsTests: XCTestCase {
    private let hostID = UUID(uuidString: "A77E0000-0000-4000-8000-000000000001")!

    func testClassificationNeverCountsAWaitingThreadAsFinished() {
        XCTAssertEqual(AgentAttentionKind(summary("a", attention: .needsYou)), .needsInput)
        XCTAssertEqual(AgentAttentionKind(summary("b", status: .waitingForInput)), .needsInput)
        XCTAssertEqual(AgentAttentionKind(summary("c", status: .waitingForInput, attention: .unreadCompletion)), .needsInput)
        XCTAssertEqual(AgentAttentionKind(summary("d", status: .finished, attention: .unreadCompletion)), .finished)
        XCTAssertEqual(AgentAttentionKind(summary("e", status: .idle, attention: .unreadCompletion)), .finished)
        XCTAssertNil(AgentAttentionKind(summary("f", status: .finished)))
        XCTAssertNil(AgentAttentionKind(summary("g", status: .working)))

        let threads = [
            summary("a", attention: .needsYou),
            summary("c", status: .waitingForInput, attention: .unreadCompletion),
            summary("d", status: .finished, attention: .unreadCompletion),
            summary("e", status: .idle, attention: .unreadCompletion),
            summary("f", status: .finished),
        ]
        let counts = AgentAttentionCounts(threads: threads)
        XCTAssertEqual(counts, AgentAttentionCounts(needsInput: 2, finished: 2))
        XCTAssertEqual(counts.total, 4)

        // The chip's count and the rows behind it come from one classifier.
        let entries = AgentAttentionTargets.entries(threads: threads, binding: { _ in nil }, isLive: { _, _ in true })
        XCTAssertEqual(entries.count, counts.total)
        XCTAssertEqual(entries.filter { $0.kind == .needsInput }.count, counts.needsInput)
        XCTAssertEqual(entries.filter { $0.kind == .finished }.count, counts.finished)
    }

    func testNeedsInputListsFirstThenNewestWithinEachKind() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let threads = [
            summary("finished-old", status: .finished, attention: .unreadCompletion, lastActivity: now.addingTimeInterval(-600)),
            summary("finished-new", status: .finished, attention: .unreadCompletion, lastActivity: now),
            summary("waiting-old", attention: .needsYou, lastActivity: now.addingTimeInterval(-900)),
            summary("finished-undated", status: .finished, attention: .unreadCompletion, lastActivity: nil),
            summary("finished-seq-low", status: .finished, attention: .unreadCompletion, lastActivity: now.addingTimeInterval(-60), sequence: 1),
            summary("finished-seq-high", status: .finished, attention: .unreadCompletion, lastActivity: now.addingTimeInterval(-60), sequence: 9),
            summary("idle", status: .idle, lastActivity: now.addingTimeInterval(60)),
        ]
        let order = AgentAttentionTargets.entries(threads: threads, binding: { _ in nil }, isLive: { _, _ in false })
            .map(\.threadID.providerSessionID)
        XCTAssertEqual(order, [
            "waiting-old",
            "finished-new",
            "finished-seq-high",
            "finished-seq-low",
            "finished-old",
            "finished-undated",
        ])
        // Input order must not leak into the result.
        let reversed = AgentAttentionTargets.entries(threads: threads.reversed(), binding: { _ in nil }, isLive: { _, _ in false })
            .map(\.threadID.providerSessionID)
        XCTAssertEqual(reversed, order)
    }

    func testLiveBindingTargetsTheExactTerminalOnAllFourTransports() {
        let sessionID = UUID()
        let cases: [(AgentTransportKind, String?, String?)] = [
            (.ssh, nil, nil),
            (.sshTmux, "3", "21"),
            (.mosh, nil, nil),
            (.moshTmux, "4", "7"),
        ]
        for (transport, windowID, paneID) in cases {
            let finished = summary("agent-\(transport.rawValue)", status: .finished, attention: .unreadCompletion)
            let binding = makeBinding(sessionID: sessionID, transport: transport, windowID: windowID, paneID: paneID)
            var consulted: [AgentThreadID] = []
            let entries = AgentAttentionTargets.entries(
                threads: [finished],
                binding: { $0 == finished.id ? binding : nil },
                isLive: { id, candidate in
                    consulted.append(id)
                    return candidate == binding
                }
            )
            XCTAssertEqual(entries.count, 1, transport.rawValue)
            let entry = entries[0]
            XCTAssertEqual(entry.kind, .finished, transport.rawValue)
            XCTAssertEqual(entry.destination, .terminal(binding), transport.rawValue)
            XCTAssertEqual(entry.terminalBinding?.liveSessionID, sessionID, transport.rawValue)
            XCTAssertEqual(entry.terminalBinding?.windowID, windowID, transport.rawValue)
            XCTAssertEqual(entry.terminalBinding?.paneID, paneID, transport.rawValue)
            XCTAssertEqual(entry.lastKnownBinding, binding, transport.rawValue)
            XCTAssertEqual(entry.title, finished.title, transport.rawValue)
            XCTAssertEqual(entry.providerName, finished.providerName, transport.rawValue)
            XCTAssertEqual(entry.hostDisplayLabel, finished.hostDisplayLabel, transport.rawValue)
            XCTAssertEqual(consulted, [finished.id], transport.rawValue)
        }
    }

    func testGoneOrDisconnectedTerminalFallsBackToAgentCenterWithoutLosingItsLocation() {
        let sessionID = UUID()
        let stale = summary("stale", status: .finished, attention: .unreadCompletion)
        let unbound = summary("unbound", status: .finished, attention: .unreadCompletion)
        let staleBinding = makeBinding(sessionID: sessionID, transport: .sshTmux, windowID: "2", paneID: "9")
        var consulted: [AgentThreadID] = []
        let entries = AgentAttentionTargets.entries(
            threads: [stale, unbound],
            binding: { $0 == stale.id ? staleBinding : nil },
            isLive: { id, _ in
                consulted.append(id)
                return false
            }
        )
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.threadID, $0) })
        XCTAssertEqual(byID[stale.id]?.destination, .agentCenter)
        XCTAssertNil(byID[stale.id]?.terminalBinding)
        XCTAssertEqual(byID[stale.id]?.lastKnownBinding, staleBinding)
        XCTAssertEqual(byID[unbound.id]?.destination, .agentCenter)
        XCTAssertNil(byID[unbound.id]?.lastKnownBinding)
        // Liveness is asked only about a binding that exists.
        XCTAssertEqual(consulted, [stale.id])
    }

    /// Opening a pane re-proves the agent's process there. A binding observed
    /// without a process ID can never pass that proof, so it must not be
    /// offered as a jump even while its route is live.
    func testBindingWithoutAProcessIDIsReviewableButNeverAJumpTarget() {
        let sessionID = UUID()
        let observed = summary("observed", status: .finished, attention: .unreadCompletion)
        let proven = summary("proven", status: .finished, attention: .unreadCompletion)
        let observedBinding = makeBinding(sessionID: sessionID, transport: .moshTmux, windowID: "1", paneID: "4", agentPID: nil)
        let provenBinding = makeBinding(sessionID: sessionID, transport: .moshTmux, windowID: "1", paneID: "5")
        let entries = AgentAttentionTargets.entries(
            threads: [observed, proven],
            binding: { $0 == observed.id ? observedBinding : provenBinding },
            isLive: { _, _ in true }
        )
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.threadID, $0) })
        XCTAssertEqual(byID[observed.id]?.destination, .agentCenter)
        XCTAssertEqual(byID[observed.id]?.lastKnownBinding, observedBinding)
        XCTAssertEqual(byID[proven.id]?.destination, .terminal(provenBinding))
    }

    func testNoAttentionMeansNoRows() {
        let entries = AgentAttentionTargets.entries(
            threads: [summary("idle", status: .idle), summary("working", status: .working)],
            binding: { _ in XCTFail("no row should look up a binding"); return nil },
            isLive: { _, _ in XCTFail("no row should check liveness"); return true }
        )
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(AgentAttentionCounts(threads: []).total, 0)
    }

    private func summary(
        _ session: String,
        status: AgentStatus = .idle,
        attention: AgentAttention = .none,
        lastActivity: Date? = Date(timeIntervalSince1970: 1_700_000_000),
        sequence: UInt64 = 0
    ) -> AgentThreadSummary {
        AgentThreadSummary(
            id: AgentThreadID(hostID: hostID, providerID: .claude, providerSessionID: session)!,
            title: "title \(session)",
            providerName: "Claude Code",
            hostDisplayLabel: "fixture host",
            status: status,
            attention: attention,
            lastActivitySequence: sequence,
            lastActivity: lastActivity,
            availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: false)
        )
    }

    private func makeBinding(
        sessionID: UUID,
        transport: AgentTransportKind,
        windowID: String?,
        paneID: String?,
        agentPID: Int? = 42
    ) -> AgentTerminalBinding {
        let tmux = windowID != nil || paneID != nil
        return AgentTerminalBinding(
            liveSessionID: sessionID,
            carrierGeneration: 1,
            incarnation: AgentIncarnationToken("incarnation-\(transport.rawValue)")!,
            transport: transport,
            tmuxSession: tmux ? "fixture" : nil,
            windowID: windowID,
            paneID: paneID,
            agentPID: agentPID,
            capabilities: tmux ? [.observe, .send, .tmux] : [.observe, .send]
        )
    }
}


final class PaneThreadChipTests: XCTestCase {
    func testFinalSpecTableAndPhoneRouting() {
        // Table rows 1–4: own state is excluded from other agents' words.
        XCTAssertEqual(PaneThreadChip.project(.init(status: "working")).route, "thread")
        XCTAssertEqual(PaneThreadChip.project(.init(status: "idle")).state, "idle")
        let other = PaneThreadChip.project(.init(status: "working", waiting: 1))
        XCTAssertEqual(other.state, "working"); XCTAssertTrue(other.breathes)
        XCTAssertEqual(other.waiting, 1); XCTAssertEqual(other.route, "list")
        let own = PaneThreadChip.project(.init(status: "waitingForInput", ownTone: "waiting", waiting: 1))
        XCTAssertEqual(own.state, "needsYou"); XCTAssertEqual(own.waiting, 0); XCTAssertEqual(own.route, "thread")
        // Rows 5–6: the identity is resolved by the platform; raw and tmux
        // use precisely the same policy with a known current thread.
        for _ in ["restarted", "raw ssh", "raw mosh", "ssh+tmux", "mosh+tmux"] {
            XCTAssertEqual(PaneThreadChip.project(.init(status: "working")).route, "thread")
        }
        // Rows 7–10: unknown thread, shell, no attention, disabled center.
        XCTAssertFalse(PaneThreadChip.project(.init()).visible)
        XCTAssertEqual(PaneThreadChip.project(.init(finished: 1)).route, "list")
        XCTAssertEqual(PaneThreadChip.project(.init(status: nil, waiting: 1)).state, nil)
        let disabled = PaneThreadChip.project(.init(enabled: false, status: "working", failed: 1))
        XCTAssertNil(disabled.state); XCTAssertEqual(disabled.route, "list")
        XCTAssertFalse(PaneThreadChip.project(.init(enabled: false, status: "working")).visible)
        let phone = PaneThreadChip.project(.init(status: "working", waiting: 9, failed: 2, finished: 3, compact: true))
        XCTAssertEqual(phone.route, "thread"); XCTAssertEqual(phone.waiting + phone.failed + phone.finished, 0)
        XCTAssertFalse(PaneThreadChip.project(.init(waiting: 1, compact: true)).visible)
    }

    func testRoundTwoColourAndCountGlyphsDoNotChangeActivityOrRouting() {
        let states = [("working", "none", "working", "green"), ("finished", "none", "finished", "green"),
            ("idle", "none", "idle", "neutral"), ("waitingForInput", "none", "needsYou", "amber"),
            ("unavailable", "none", "failed", "red")]
        for (status, attention, state, tone) in states {
            for waiting in [0, 1, 4] {
                for compact in [false, true] {
                    for reduced in [false, true] {
                        for active in [false, true] {
                            let chip = PaneThreadChip.project(.init(status: status, attention: attention,
                                lifecycleEvents: state == "failed" ? ["StopFailure"] : [],
                                waiting: waiting, failed: 2, finished: 3, compact: compact,
                                reduceMotion: reduced, active: active))
                            XCTAssertEqual(chip.state, state)
                            XCTAssertEqual(chip.glyphTone, compact ? tone : waiting > 0 || state == "needsYou" ? "amber" : "red")
                            XCTAssertEqual(chip.breathes, state == "working" && !reduced && active)
                            XCTAssertEqual(chip.workingMark, state == "working" && reduced)
                            XCTAssertEqual(chip.route, compact ? "thread" : "list")
                            XCTAssertEqual(chip.countGlyphs.map(\.kind), compact ? [] : waiting > 0 ? ["waiting", "failed", "finished"] : ["failed", "finished"])
                            XCTAssertEqual(chip.countGlyphs.map(\.count), compact ? [] : waiting > 0 ? [waiting, 2, 3] : [2, 3])
                            XCTAssertEqual(chip.countGlyphs.map(\.tone), compact ? [] : waiting > 0 ? ["amber", "red", "green"] : ["red", "green"])
                        }
                    }
                }
            }
        }
        // Own waiting is removed before colour selection. Bad counts cannot tint.
        let own = PaneThreadChip.project(.init(status: "working", ownTone: "waiting", waiting: 1))
        XCTAssertEqual(own.glyphTone, "green"); XCTAssertTrue(own.countGlyphs.isEmpty)
        XCTAssertEqual(PaneThreadChip.project(.init(status: "idle", waiting: -1)).glyphTone, "neutral")
        XCTAssertEqual(PaneThreadChip.project(.init(waiting: 2)).glyphTone, "amber")
        XCTAssertEqual(PaneThreadChip.project(.init(enabled: false, status: "working", waiting: 2)).glyphTone, "amber")
        for input in [PaneThreadChip.Input(), .init(enabled: false, status: "working")] {
            XCTAssertNil(PaneThreadChip.project(input).glyphTone)
        }
    }

    func testMostUrgentOwnStateOrDisplayedCountSetsSparkleAndCapsuleTone() {
        // These are the same merged counts that tint the capsule. The legacy
        // agentWaiting input cannot make a displayed waiting mark disagree.
        for status in [nil, "working", "finished", "idle", "waitingForInput", "unavailable"] as [String?] {
            for waiting in [0, 1] { for failed in [0, 2] { for finished in [0, 3] {
                for reduced in [false, true] { for active in [false, true] {
                    let chip = PaneThreadChip.project(.init(status: status,
                        lifecycleEvents: status == "unavailable" ? ["StopFailure"] : [], agentWaiting: 0,
                        waiting: waiting, failed: failed, finished: finished, reduceMotion: reduced, active: active))
                    let expected: String? = waiting > 0 || status == "waitingForInput" ? "amber"
                        : failed > 0 || status == "unavailable" ? "red"
                        : finished > 0 || status == "working" || status == "finished" ? "green"
                        : status == nil ? nil : "neutral"
                    XCTAssertEqual(chip.glyphTone, expected)
                    XCTAssertEqual(chip.breathes, status == "working" && !reduced && active)
                    XCTAssertEqual(chip.workingMark, status == "working" && reduced)
                } }
            } } }
        }
        let own = PaneThreadChip.project(.init(status: "working", ownTone: "waiting", agentWaiting: 1, waiting: 2))
        XCTAssertEqual(own.glyphTone, "amber"); XCTAssertEqual(own.waiting, 1)
        XCTAssertEqual(PaneThreadChip.project(.init(status: "idle", ownTone: "failed", failed: 1)).glyphTone, "neutral")
        XCTAssertEqual(PaneThreadChip.project(.init(status: "idle", ownTone: "finished", finished: 1)).glyphTone, "neutral")
    }

    func testUnrelatedOwnProgramDoesNotHideAnotherAgentsWaitingColour() {
        for compact in [false, true] {
            let chip = PaneThreadChip.project(.init(status: "working", programState: "working", ownTone: "waiting",
                agentWaiting: 1, waiting: 2, compact: compact))
            XCTAssertEqual(chip.state, "working")
            XCTAssertEqual(chip.glyphTone, compact ? "green" : "amber")
            XCTAssertEqual(chip.waiting, compact ? 0 : 1)
            XCTAssertEqual(PaneThreadChip.project(.init(status: "working", ownTone: "waiting",
                agentWaiting: 0, waiting: 1, compact: compact)).glyphTone, "green")
        }
    }

    func testEveryStateAndMotionVariant() {
        for (status, attention, program, expected) in [
            ("working", "none", "", "working"), ("idle", "none", "", "idle"),
            ("idle", "unreadCompletion", "", "finished"), ("finished", "none", "", "finished"),
            ("idle", "needsYou", "", "needsYou"), ("working", "needsYou", "working", "working"),
            ("working", "none", "blocked", "needsYou"), ("idle", "none", "error", "failed"),
            ("idle", "none", "done", "finished"),
            ("working", "none", "done", "working"), ("working", "none", "error", "working"),
            ("waitingForInput", "needsYou", "done", "needsYou")
        ] {
            for reduced in [false, true] {
                for active in [false, true] {
                    let chip = PaneThreadChip.project(.init(status: status, attention: attention,
                        programState: program, reduceMotion: reduced, active: active))
                    XCTAssertEqual(chip.state, expected)
                    XCTAssertEqual(chip.breathes, expected == "working" && !reduced && active)
                    XCTAssertEqual(chip.workingMark, expected == "working" && reduced)
                }
            }
        }
    }

    func testCanonicalLifecycleSeparatesFinishedAndFailedFromUnreadAttention() {
        XCTAssertEqual(PaneThreadChip.project(.init(status: "idle", lifecycleEvents: ["Stop", "Notification"])).state, "finished")
        XCTAssertEqual(PaneThreadChip.project(.init(status: "unavailable", lifecycleEvents: ["StopFailure"])).state, "failed")
        XCTAssertEqual(PaneThreadChip.project(.init(status: "working", lifecycleEvents: ["StopFailure", "UserPromptSubmit"])).state, "working")
        XCTAssertEqual(PaneThreadChip.project(.init(status: "idle", lifecycleEvents: ["Stop", "SessionStart"])).state, "idle")
    }

    func testCurrentReportsOverrideRetainedResultsAndKeepOwnToneSubtraction() {
        let cases: [(String, String, String?, String, String?, String)] = [
            ("Stop", "idle", "blocked", "none", "waiting", "needsYou"),
            ("Stop", "idle", "working", "none", nil, "working"),
            ("Stop", "idle", nil, "none", nil, "finished"),
            ("Stop", "idle", nil, "unreadCompletion", "finished", "finished"),
            ("StopFailure", "unavailable", "blocked", "none", "waiting", "needsYou"),
            ("StopFailure", "unavailable", "working", "none", nil, "working"),
            ("StopFailure", "unavailable", nil, "none", nil, "failed"),
            ("StopFailure", "unavailable", "error", "none", "failed", "failed"),
            ("StopFailure", "idle", "blocked", "none", "waiting", "needsYou"),
            ("StopFailure", "idle", "working", "none", nil, "working"),
            ("StopFailure", "idle", nil, "none", nil, "idle"),
        ]
        for (event, status, program, attention, tone, expected) in cases {
            let chip = PaneThreadChip.project(.init(status: status, attention: attention,
                lifecycleEvents: [event], programState: program, ownTone: tone,
                waiting: 2, failed: 2, finished: 2))
            XCTAssertEqual(chip.state, expected, "\(event), \(program ?? "no report")")
            XCTAssertEqual(chip.waiting, tone == "waiting" ? 1 : 2)
            XCTAssertEqual(chip.failed, tone == "failed" ? 1 : 2)
            XCTAssertEqual(chip.finished, tone == "finished" ? 1 : 2)
            XCTAssertEqual(chip.route, "list")
        }
    }

    func testCountsSubtractExactlyOneOwnMergedToneAndClamp() {
        for tone in ["waiting", "failed", "finished"] {
            let chip = PaneThreadChip.project(.init(status: "idle", ownTone: tone, waiting: 2, failed: 2, finished: 2))
            XCTAssertEqual(chip.waiting, tone == "waiting" ? 1 : 2)
            XCTAssertEqual(chip.failed, tone == "failed" ? 1 : 2)
            XCTAssertEqual(chip.finished, tone == "finished" ? 1 : 2)
            XCTAssertEqual(chip.route, "list")
            XCTAssertFalse(PaneThreadChip.project(.init(status: "idle", ownTone: tone)).route == "list")
        }
    }
}
