import XCTest
import UIKit
import SwiftUI
import TesseraCore
@testable import Tessera

@MainActor
final class AgentStatusHelpTests: XCTestCase {
    func testPaneSparkleStaysOnNeighbourCentreWithAndWithoutWorkingDots() throws {
        let glyph = PaneThreadGlyphView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        let image = try XCTUnwrap(glyph.viewWithTag(1) as? UIImageView)
        let dots = try XCTUnwrap(glyph.viewWithTag(2))
        let neighbour = UIImageView(image: UIImage(systemName: "folder"))
        for slotHeight in [16.25, 20.0, 21, 24, 27.5, 44] {
            glyph.frame = CGRect(x: 0, y: (44 - slotHeight) / 2, width: 20, height: slotHeight)
            neighbour.frame = CGRect(x: 50, y: 12, width: 20, height: 20)
            for working in [false, true] {
                dots.isHidden = !working
                glyph.setNeedsLayout(); glyph.layoutIfNeeded()
                XCTAssertEqual(glyph.frame.minY + image.frame.midY, neighbour.frame.midY, accuracy: 0.5)
                XCTAssertGreaterThan(dots.frame.midY, image.frame.midY)
            }
        }
    }

    func testChipHasExactlyOneSparkleWithOthersAndStatusSymbolsInCountOrder() throws {
        for (kind, symbol) in [("waiting", "exclamationmark"), ("failed", "xmark"),
                                ("finished", "checkmark"), ("unknown", "checkmark")] {
            XCTAssertEqual(PaneThreadCountGlyphs.symbol(kind), symbol)
            XCTAssertNotNil(UIImage(systemName: symbol))
            XCTAssertNotEqual(symbol, "sparkles")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for status in ["working", nil] as [String?] {
            let chip = PaneThreadChip.project(.init(status: status, waiting: 1, failed: 2, finished: 3, reduceMotion: true))
            let controller = UIHostingController(rootView: PaneThreadChipGlyphs(chip: chip, provider: "codex",
                T: .make(mode: .dark, accent: .blue)))
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 400, height: 100)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.layoutIfNeeded()
            func sparkleCount(_ view: UIView) -> Int {
                (view is PaneThreadGlyphView ? 1 : 0) + view.subviews.reduce(0) { $0 + sparkleCount($1) }
            }
            XCTAssertEqual(sparkleCount(controller.view), 1, "own state: \(status ?? "no agent")")
            XCTAssertEqual(PaneThreadGlyph.countSummary(chip.countGlyphs), "1 waiting, 2 failed, 3 finished")
        }
    }

    func testLegendSwatchesMatchProductionMappings() {
        let entries = AgentStatusLegend.entries
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(Set(entries.map(\.section)), Set(AgentStatusLegend.Section.allCases))
        for entry in entries {
            switch entry.section {
            case .dots:
                XCTAssertEqual(AgentThreadDot.tone(status: entry.input.status!, attention: entry.input.attention), entry.tone, entry.id)
                XCTAssertEqual(entry.breathes, AgentThreadDot.motion(status: entry.input.status!) == .breathing, entry.id)
                XCTAssertEqual(AgentThreadDot.motion(status: entry.input.status!, reduceMotion: true),
                    entry.breathes ? .glow : .steady, entry.id)
            case .pane:
                XCTAssertEqual(PaneThreadChip.project(entry.input).glyphTone, entry.tone, entry.id)
            case .counts:
                let glyph = PaneThreadChip.project(entry.input).countGlyphs.first
                XCTAssertEqual(glyph?.kind, entry.countKind, entry.id)
                XCTAssertEqual(glyph?.tone, entry.tone, entry.id)
            }
            XCTAssertFalse(entry.words.isEmpty)
        }
    }

    func testDotAttentionOverridesEveryStatusAndIdleStaysFaint() {
        for status in ["working", "finished", "waitingForInput", "idle", "unavailable"] {
            XCTAssertEqual(AgentThreadDot.tone(status: status, attention: "needsYou"), "amber")
        }
        XCTAssertEqual(AgentThreadDot.tone(status: "waitingForInput", attention: "unreadCompletion"), "amber")
        XCTAssertEqual(AgentThreadDot.tone(status: "idle", attention: "unreadCompletion"), "faint")
        XCTAssertEqual(AgentThreadDot.tone(status: "unavailable", attention: "none"), "faint")
    }

    func testWorkingMotionIsSharedByRowsTitlesAndLegendIncludingAmber() {
        for status in ["working", "finished", "idle", "waitingForInput", "unavailable"] {
            for attention in ["none", "needsYou"] {
                let title = AgentThreadTitleStatus.resolve(program: nil, enabled: false,
                    status: TesseraCore.AgentStatus(rawValue: status)!,
                    attention: attention == "needsYou" ? .needsYou : .none)
                XCTAssertEqual(AgentThreadDot.motion(status: status), status == "working" ? .breathing : .steady)
                XCTAssertEqual(AgentThreadDot.motion(status: title.dotStatus), AgentThreadDot.motion(status: status))
                for reduced in [false, true] {
                    for suppressed in [false, true] {
                        XCTAssertEqual(AgentThreadDot.motion(status: status, reduceMotion: reduced, motionSuppressed: suppressed),
                            status != "working" ? .steady : reduced || suppressed ? .glow : .breathing)
                    }
                }
            }
        }
    }

    func testDotLayerMatchesPaneTimingAndResetsForMotionAndStatusChanges() throws {
        let dot = AgentThreadDotLayerView(frame: CGRect(x: 0, y: 0, width: 7, height: 7))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(dot)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for color in [UIColor.green, .orange] {
            dot.configure(color: color, motion: .breathing)
            let animation = try XCTUnwrap(dot.layer.animation(forKey: "thread-working") as? CABasicAnimation)
            XCTAssertEqual(animation.keyPath, "opacity")
            XCTAssertEqual(animation.fromValue as? Double, 1)
            XCTAssertEqual(animation.toValue as? Double, 0.35)
            XCTAssertEqual(animation.duration, 1.15)
            XCTAssertTrue(animation.autoreverses)
            XCTAssertEqual(animation.repeatCount, .infinity)
            XCTAssertNil(animation.timingFunction, "match the pane glyph's default CA timing")
            XCTAssertEqual(dot.layer.shadowOpacity, 0)
            dot.configure(color: color, motion: .glow)
            XCTAssertNil(dot.layer.animation(forKey: "thread-working"))
            XCTAssertEqual(dot.layer.opacity, 1)
            XCTAssertEqual(dot.layer.shadowOpacity, 0.6)
            dot.configure(color: color, motion: .steady)
            XCTAssertNil(dot.layer.animation(forKey: "thread-working"))
            XCTAssertEqual(dot.layer.shadowOpacity, 0)
            XCTAssertEqual(dot.bounds.size, CGSize(width: 7, height: 7))
        }
        // The transcript's subagent dots keep their existing smaller layout.
        dot.bounds.size = CGSize(width: 6, height: 6)
        dot.setNeedsLayout(); dot.layoutIfNeeded()
        XCTAssertEqual(dot.layer.cornerRadius, 3)
    }

    func testBreathingDotRecoversOnActivationAndWindowReentry() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let dot = AgentThreadDotLayerView(frame: CGRect(x: 0, y: 0, width: 7, height: 7))
        let key = "thread-working"
        dot.configure(color: .green, motion: .breathing)
        window.addSubview(dot)
        XCTAssertNotNil(dot.layer.animation(forKey: key))

        dot.layer.removeAllAnimations()
        XCTAssertNil(dot.layer.animation(forKey: key))
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
        XCTAssertNotNil(dot.layer.animation(forKey: key))

        dot.removeFromSuperview()
        XCTAssertNil(dot.layer.animation(forKey: key))
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
        XCTAssertNil(dot.layer.animation(forKey: key))

        window.addSubview(dot)
        XCTAssertNotNil(dot.layer.animation(forKey: key))
    }

    func testStaticDotStaysStaticOnActivationAndWindowReentry() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let dot = AgentThreadDotLayerView(frame: CGRect(x: 0, y: 0, width: 7, height: 7))
        let key = "thread-working"
        window.addSubview(dot)

        for motion: AgentThreadDot.Motion in [.steady, .glow] {
            dot.configure(color: .green, motion: .breathing)
            XCTAssertNotNil(dot.layer.animation(forKey: key))
            dot.configure(color: .green, motion: motion)
            XCTAssertNil(dot.layer.animation(forKey: key))

            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
            XCTAssertNil(dot.layer.animation(forKey: key))

            dot.removeFromSuperview()
            window.addSubview(dot)
            XCTAssertNil(dot.layer.animation(forKey: key))
        }
    }

    func testTooltipIncludesProviderStateOtherCountsAndShortcutInOrder() {
        XCTAssertEqual(PaneThreadTooltipText.build(provider: "codex", stateWords: "working",
            countSummary: "2 waiting, 1 failed", chord: "⇧⌘A", focused: true),
            "codex · working\n2 waiting, 1 failed\n⇧⌘A opens its thread")
        for state in ["working", "finished", "needsYou", "failed", "idle"] {
            XCTAssertEqual(PaneThreadTooltipText.build(provider: "claude", stateWords: PaneThreadGlyph.words(state),
                countSummary: "", chord: nil, focused: true), "claude · \(PaneThreadGlyph.words(state))")
        }
        XCTAssertNil(PaneThreadTooltipText.build(provider: "", stateWords: nil, countSummary: "1 waiting", chord: "⇧⌘A", focused: true))
    }

    func testUnfocusedPaneOmitsShortcutButKeepsStateAndCounts() {
        XCTAssertEqual(PaneThreadTooltipText.build(provider: "codex", stateWords: "working",
            countSummary: "1 waiting", chord: "⇧⌘A", focused: false), "codex · working\n1 waiting")
    }

    func testTooltipUsesReboundShortcutAndOmitsDeliberateUnbind() throws {
        let suite = "AgentStatusHelpTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShortcutStore(defaults: defaults)
        store.setBinding(.cmdShift("o"), for: .toggleAgentCenter)
        let chord = StoredShortcut.binding(.toggleAgentCenter, in: store)?.rendered(.glyph)
        XCTAssertEqual(chord, "⇧⌘O")
        XCTAssertEqual(StoredShortcut.binding(.toggleAgentCenter, in: store)?.rendered(.words), "shift-cmd-o")
        XCTAssertTrue(PaneThreadTooltipText.build(provider: "codex", stateWords: "idle", countSummary: "", chord: chord, focused: true)!.contains("⇧⌘O"))
        store.setBinding(nil, for: .toggleAgentCenter)
        XCTAssertNil(StoredShortcut.binding(.toggleAgentCenter, in: store))
        XCTAssertEqual(PaneThreadTooltipText.build(provider: "codex", stateWords: "idle", countSummary: "",
            chord: StoredShortcut.binding(.toggleAgentCenter, in: store)?.rendered(.glyph), focused: true), "codex · idle")
    }

    func testCompactLegendExceptionAndReduceMotionMatchCore() {
        var input = PaneThreadChip.Input(status: "working", agentWaiting: 2, waiting: 2, reduceMotion: true)
        var chip = PaneThreadChip.project(input)
        XCTAssertEqual(chip.glyphTone, "amber")
        XCTAssertTrue(chip.workingMark)
        XCTAssertFalse(chip.breathes)
        input.compact = true
        chip = PaneThreadChip.project(input)
        XCTAssertEqual(chip.glyphTone, "green")
        XCTAssertTrue(chip.countGlyphs.isEmpty)
    }
}
