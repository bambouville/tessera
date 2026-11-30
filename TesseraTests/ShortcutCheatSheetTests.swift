// TesseraTests/ShortcutCheatSheetTests.swift
// Pin hold behavior, screen routing and effective-keymap projection without real
// keyboard timing, shared preferences, or a connected terminal.
import XCTest
import GameController
import SwiftUI
import UIKit
@testable import Tessera

final class ShortcutCheatSheetTests: XCTestCase {
    private var defaultsSuites: [String] = []

    override func tearDown() {
        for suite in defaultsSuites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaultsSuites.removeAll()
        super.tearDown()
    }

    @MainActor
    func testHoldPastDelayShowsOnceAndReleaseHidesOnce() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 0.79)
        XCTAssertEqual(rig.events, [])
        rig.clock.advance(by: 0.02)
        rig.clock.advance(by: 2)
        rig.detector.keyChanged(.leftCommand, pressed: true)
        XCTAssertEqual(rig.events, ["show"])
        rig.detector.keyChanged(.leftCommand, pressed: false)
        rig.detector.keyChanged(.leftCommand, pressed: false)
        rig.detector.reset()
        XCTAssertEqual(rig.events, ["show", "hide"])
    }

    @MainActor
    func testEarlyReleaseNeverShowsEvenIfCancelledWorkRuns() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 0.3)
        rig.detector.keyChanged(.leftCommand, pressed: false)
        rig.clock.advance(by: 1, includingCancelled: true)
        XCTAssertEqual(rig.events, [])
    }

    @MainActor
    func testLetterAndShiftSpoilUntilEveryCommandIsReleased() {
        for key in [CommandHoldDetector.Key.other(4), .other(225)] {
            let rig = DetectorRig()
            rig.detector.keyChanged(.leftCommand, pressed: true)
            rig.clock.advance(by: 0.3)
            rig.detector.keyChanged(key, pressed: true)
            rig.detector.keyChanged(key, pressed: false)
            rig.detector.keyChanged(.rightCommand, pressed: true)
            rig.clock.advance(by: 1, includingCancelled: true)
            rig.detector.keyChanged(.leftCommand, pressed: false)
            rig.clock.advance(by: 1)
            XCTAssertEqual(rig.events, [])
            rig.detector.keyChanged(.rightCommand, pressed: false)
            rig.detector.keyChanged(.leftCommand, pressed: true)
            rig.clock.advance(by: 0.81)
            XCTAssertEqual(rig.events, ["show"])
        }
    }

    @MainActor
    func testOtherKeyWhileShownHidesWithoutRearming() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        rig.detector.keyChanged(.other(4), pressed: true)
        rig.detector.keyChanged(.other(4), pressed: true)
        rig.detector.keyChanged(.other(4), pressed: false)
        rig.clock.advance(by: 1)
        rig.detector.keyChanged(.leftCommand, pressed: false)
        XCTAssertEqual(rig.events, ["show", "hide"])
    }

    @MainActor
    func testRightCommandAloneWorks() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.rightCommand, pressed: true)
        rig.clock.advance(by: 0.81)
        XCTAssertEqual(rig.events, ["show"])
        rig.detector.keyChanged(.rightCommand, pressed: false)
        XCTAssertEqual(rig.events, ["show", "hide"])
    }

    @MainActor
    func testOverlappingCommandsDoNotRearmAndNeedBothUp() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 0.4)
        rig.detector.keyChanged(.rightCommand, pressed: true)
        rig.clock.advance(by: 0.41)
        XCTAssertEqual(rig.events, ["show"], "the second command must not restart the delay")
        rig.detector.keyChanged(.leftCommand, pressed: false)
        XCTAssertEqual(rig.events, ["show"])
        rig.detector.keyChanged(.rightCommand, pressed: false)
        XCTAssertEqual(rig.events, ["show", "hide"])
    }

    @MainActor
    func testModifierAlreadyHeldSpoilsTheHold() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.other(225), pressed: true)
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.detector.keyChanged(.other(225), pressed: false)
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, [])
        rig.detector.keyChanged(.leftCommand, pressed: false)
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, ["show"])
    }

    @MainActor
    func testLostKeyUpIsForgottenOnlyWhenTheKeyboardSaysItIsUp() {
        let rig = DetectorRig()
        // ⇧'s key-up never arrives.
        rig.detector.keyChanged(.other(225), pressed: true)
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        rig.detector.keyChanged(.leftCommand, pressed: false)
        XCTAssertEqual(rig.events, [])

        // Still physically down: the remembered key keeps spoiling.
        rig.detector.forgetKeys { _ in true }
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        rig.detector.keyChanged(.leftCommand, pressed: false)
        XCTAssertEqual(rig.events, [])

        // Reported up: the stale entry goes and the next hold reveals.
        rig.detector.forgetKeys { _ in false }
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, ["show"])
    }

    @MainActor
    func testResetHidesAndForgetsAllHeldKeys() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        rig.detector.reset()
        rig.detector.reset()
        XCTAssertEqual(rig.events, ["show", "hide"])
        rig.detector.keyChanged(.other(225), pressed: true)
        rig.detector.reset()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, ["show", "hide", "show"])
    }

    @MainActor
    func testResetInvalidatesPendingTimerAcrossANewHold() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 0.5)
        rig.detector.reset()
        rig.detector.keyChanged(.rightCommand, pressed: true)
        rig.clock.advance(by: 0.31, includingCancelled: true)
        XCTAssertEqual(rig.events, [])
        rig.clock.advance(by: 0.5)
        XCTAssertEqual(rig.events, ["show"])
    }

    @MainActor
    func testPermissionIsEvaluatedAtFireTimeAndDoesNotRearm() {
        let rig = DetectorRig()
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.allowed = false
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, [])
        rig.allowed = true
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, [])
        rig.detector.keyChanged(.leftCommand, pressed: false)
        rig.allowed = false
        rig.detector.keyChanged(.leftCommand, pressed: true)
        rig.allowed = true
        rig.clock.advance(by: 1)
        XCTAssertEqual(rig.events, ["show"])
    }

    @MainActor
    func testDefaultsListEveryBoundActionInRegistryGroupOrder() throws {
        let store = try makeStore()
        let defaults = ShortcutCheatSheet.sections(store: nil, notation: .glyph)
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .glyph), defaults)
        let groups = ShortcutGroup.allCases.filter { $0 != .custom }
        XCTAssertEqual(defaults.map(\.id), groups.map(\.id))
        for (section, group) in zip(defaults, groups) {
            XCTAssertEqual(section.title, group.title)
            XCTAssertEqual(section.rows.map(\.id), ShortcutAction.allCases.filter {
                $0.group == group && $0.defaultBinding != nil
            }.map(\.id))
        }
        let ids = defaults.flatMap(\.rows).map(\.id)
        XCTAssertEqual(ids.count, ShortcutAction.allCases.filter { $0.defaultBinding != nil }.count)
        XCTAssertFalse(ids.contains(ShortcutAction.tmuxMoveWindowLeft.id))
        XCTAssertFalse(ids.contains(ShortcutAction.tmuxMoveWindowRight.id))
        XCTAssertEqual(defaults.first { $0.id == "tmux" }?.note,
                       String(localized: "— Live only while a tmux session is attached"))
        XCTAssertEqual(defaults.first { $0.id == "panes" }?.note,
                       String(localized: "— Live once a window holds more than one pane"))
    }

    @MainActor
    func testArtifactsAppearsBesideAgentCenterAndFollowsRemappingAndUnbinding() throws {
        let store = try makeStore()
        let global = try XCTUnwrap(ShortcutCheatSheet.sections(store: store, notation: .glyph)
            .first { $0.id == ShortcutGroup.global.id })
        let agentsIndex = try XCTUnwrap(global.rows.firstIndex { $0.id == ShortcutAction.toggleAgentCenter.id })
        XCTAssertEqual(global.rows[agentsIndex + 1].id, ShortcutAction.toggleArtifacts.id)
        XCTAssertEqual(global.rows[agentsIndex + 1].chord, "⇧⌘B")
        store.setBinding(.cmdShift("o"), for: .toggleArtifacts)
        let remapped = ShortcutCheatSheet.sections(store: store, notation: .words).flatMap(\.rows)
        XCTAssertEqual(remapped.first { $0.id == ShortcutAction.toggleArtifacts.id }?.chord, "shift-cmd-o")
        store.setBinding(nil, for: .toggleArtifacts)
        let unbound = ShortcutCheatSheet.sections(store: store, notation: .glyph).flatMap(\.rows)
        XCTAssertFalse(unbound.contains { $0.id == ShortcutAction.toggleArtifacts.id })
    }

    @MainActor
    func testRemapAndUnbindAreReflectedWithoutRestoringDefaults() throws {
        let store = try makeStore()
        store.setBinding(.cmdShift("p"), for: .openSettings)
        var rows = ShortcutCheatSheet.sections(store: store, notation: .glyph).flatMap(\.rows)
        XCTAssertEqual(rows.first { $0.id == ShortcutAction.openSettings.id }?.chord, "⇧⌘P")
        store.setBinding(nil, for: .openSettings)
        rows = ShortcutCheatSheet.sections(store: store, notation: .glyph).flatMap(\.rows)
        XCTAssertFalse(rows.contains { $0.id == ShortcutAction.openSettings.id })
        // Persistence must preserve the deliberate unbind as well.
        let reloaded = try XCTUnwrap(defaultsSuites.last.flatMap { UserDefaults(suiteName: $0) })
        let reloadedRows = ShortcutCheatSheet.sections(
            store: ShortcutStore(defaults: reloaded), notation: .glyph
        ).flatMap(\.rows)
        XCTAssertFalse(reloadedRows.contains { $0.id == ShortcutAction.openSettings.id })
    }

    @MainActor
    func testDigitBlockUsesCompactRangeInBothNotationsAndFollowsRemapping() throws {
        for (notation, expected) in [(ModifierNotation.glyph, "⌘1–9"), (.words, "cmd-1–9")] {
            let row = ShortcutCheatSheet.sections(store: nil, notation: notation)
                .flatMap(\.rows).first { $0.id == ShortcutAction.tmuxSelectWindow.id }
            XCTAssertEqual(row?.chord, expected)
        }
        let store = try makeStore()
        store.setBinding(KeyBinding([.command, .shift], .character("1")), for: .tmuxSelectWindow)
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .glyph)
            .flatMap(\.rows).first { $0.id == ShortcutAction.tmuxSelectWindow.id }?.chord, "⇧⌘1–9")
    }

    @MainActor
    func testBoundCustomsAppearLastInStoreOrderWithStableIDsAndUntitledFallback() throws {
        let store = try makeStore()
        let first = CustomShortcut(name: "deploy", binding: .cmd("y"), tokens: [.text("deploy")])
        let chipOnly = CustomShortcut(name: "chip only", tokens: [.text("x")])
        let nameless = CustomShortcut(name: "", binding: .cmd("u"), tokens: [])
        for shortcut in [first, chipOnly, nameless] { store.upsert(shortcut) }
        let sections = ShortcutCheatSheet.sections(store: store, notation: .glyph)
        let custom = try XCTUnwrap(sections.last)
        XCTAssertEqual(custom.id, ShortcutGroup.custom.id)
        XCTAssertEqual(custom.title, ShortcutGroup.custom.title)
        XCTAssertEqual(custom.rows.map(\.id), [first.chipRawID, nameless.chipRawID])
        XCTAssertEqual(custom.rows.map(\.title), ["deploy", String(localized: "Untitled")])
        XCTAssertEqual(custom.rows.map(\.chord), ["⌘Y", "⌘U"])
        let words = try XCTUnwrap(ShortcutCheatSheet.sections(store: store, notation: .words).last)
        XCTAssertEqual(words.rows.map(\.id), custom.rows.map(\.id))
        XCTAssertEqual(words.rows.map(\.chord), ["cmd-y", "cmd-u"])
    }

    @MainActor
    func testFunctionKeysKeepTheirWholeLabelInTheSheetAndRecorder() throws {
        let store = try makeStore()
        for number in 1...12 {
            let binding = KeyBinding([.command], .function(number))
            store.upsert(CustomShortcut(name: "f\(number)", binding: binding, tokens: []))
            XCTAssertEqual(binding.renderedParts(.glyph), ["⌘", "F\(number)"])
            XCTAssertEqual(binding.renderedParts(.words), ["cmd", "f\(number)"])
        }
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .glyph).last?.rows.map(\.chord),
                       (1...12).map { "⌘F\($0)" })
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .words).last?.rows.map(\.chord),
                       (1...12).map { "cmd-f\($0)" })
    }

    @MainActor
    func testEmptyBuiltInAndCustomSectionsAreOmitted() throws {
        let store = try makeStore()
        for action in ShortcutAction.actions(in: .global) { store.setBinding(nil, for: action) }
        store.upsert(CustomShortcut(name: "chip only", tokens: []))
        let sections = ShortcutCheatSheet.sections(store: store, notation: .glyph)
        XCTAssertFalse(sections.contains { $0.id == ShortcutGroup.global.id || $0.id == ShortcutGroup.custom.id })
        for action in ShortcutAction.allCases { store.setBinding(nil, for: action) }
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .glyph), [])
    }

    @MainActor
    func testWholeSectionsKeepReadingOrderAcrossColumnCounts() {
        let sections = ShortcutCheatSheet.sections(store: nil, notation: .glyph)
        for count in 1...3 {
            let columns = ShortcutCheatSheetColumns.balanced(sections, count: count)
            XCTAssertEqual(columns.count, count)
            XCTAssertTrue(columns.allSatisfy { !$0.isEmpty })
            XCTAssertEqual(columns.flatMap { $0 }, sections)
        }
        XCTAssertEqual(ShortcutCheatSheetColumns.balanced([], count: 3), [])
    }

    @MainActor
    func testHubMulticastsInSubscriptionOrderAndCancellationIsImmediate() {
        let hub = HardwareKeyboardEvents(observesHardware: false)
        var received: [String] = []
        let first = hub.subscribe { key, pressed in received.append("first:\(key.rawValue):\(pressed)") }
        let second = hub.subscribe { key, pressed in received.append("second:\(key.rawValue):\(pressed)") }
        defer { first.cancel(); second.cancel() }
        hub.deliver(keyCode: .leftGUI, pressed: true)
        XCTAssertEqual(received, ["first:\(GCKeyCode.leftGUI.rawValue):true", "second:\(GCKeyCode.leftGUI.rawValue):true"])
        first.cancel()
        first.cancel()
        received.removeAll()
        hub.deliver(keyCode: .leftGUI, pressed: false)
        XCTAssertEqual(received, ["second:\(GCKeyCode.leftGUI.rawValue):false"])
    }

    @MainActor
    func testHubDoesNotRetainSubscriptions() {
        let hub = HardwareKeyboardEvents(observesHardware: false)
        var count = 0
        var token: HardwareKeyboardSubscription? = hub.subscribe { _, _ in count += 1 }
        weak let released = token
        hub.deliver(keyCode: .rightGUI, pressed: true)
        XCTAssertEqual(count, 1)
        token = nil
        XCTAssertNil(released)
        hub.deliver(keyCode: .rightGUI, pressed: false)
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testEarlierSubscriberCanCancelALaterSubscriberDuringDelivery() {
        let hub = HardwareKeyboardEvents(observesHardware: false)
        var received: [String] = []
        var later: HardwareKeyboardSubscription?
        let first = hub.subscribe { _, _ in received.append("first"); later?.cancel() }
        later = hub.subscribe { _, _ in received.append("later") }
        defer { first.cancel(); later?.cancel() }
        hub.deliver(keyCode: .leftGUI, pressed: true)
        XCTAssertEqual(received, ["first"])
    }

    @MainActor
    func testEveryScreenPrependsItsLocalSectionWithoutChangingRegistry() throws {
        let expected: [ScreenShortcutContext.Screen: [String]] = [
            .agentList: ["searchThreads", "newAgent", "previousThread", "nextThread", "openTerminal"],
            .agentThread: ["searchThreads", "newAgent", "openTerminal"],
            .agentComposer: ["searchThreads", "newAgent", "sendMessage", "interrupt"],
            .changeset: ["nextChange", "previousChange", "nextFile", "previousFile", "layout", "fullFile", "viewed"],
            .files: ["completePath", "previousItem", "nextItem", "openPath", "cancelPath"],
            .find: ["nextMatch", "previousMatch", "dismiss"],
            .palette: ["previousItem", "nextItem", "openSelection", "dismiss"],
            .address: ["previousItem", "nextItem", "openSelection", "dismiss"],
            .terminal: ["pageUp", "pageDown"], .continuation: ["takeBack"], .artifactOverview: ["dismiss"],
            .artifacts: ShortcutAction.browserActions.map(\.id)
        ]
        let store = try makeStore()
        store.setBinding(.cmdShift("z"), for: .toggleAgentCenter)
        store.setBinding(nil, for: .newHost)
        let registry = ShortcutCheatSheet.sections(store: store, notation: .words)
        for screen in ScreenShortcutContext.Screen.allCases {
            let sections = ShortcutCheatSheet.sections(store: store, notation: .words, context: .standard(screen))
            XCTAssertEqual(sections.first?.id, "screen:" + screen.rawValue)
            XCTAssertEqual(sections.first?.rows.map(\.id), expected[screen]?.map { "screen:" + $0 })
            XCTAssertEqual(Array(sections.dropFirst()), registry)
        }
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .words,
            context: ScreenShortcutContext(screen: .changeset)), registry)
        let unknown = ScreenShortcutContext.Screen(rawValue: "future screen").map { ScreenShortcutContext.standard($0) }
        XCTAssertEqual(ShortcutCheatSheet.sections(store: store, notation: .words, context: unknown), registry)
    }

    @MainActor
    func testBrowserLocalRowsUseEffectiveBindingsAndAvailability() throws {
        let store = try makeStore()
        store.setBinding(nil, for: .browserNewTab)
        store.setBinding(.cmdShift("y"), for: .browserReload)
        let context = ScreenShortcutContext(screen: .artifacts, registryActions: [.browserNewTab, .browserReload])
        let rows = try XCTUnwrap(ShortcutCheatSheet.sections(store: store, notation: .glyph, context: context).first?.rows)
        XCTAssertEqual(rows.map(\.id), ["screen:" + ShortcutAction.browserReload.id])
        XCTAssertEqual(rows.first?.chord, KeyBinding.cmdShift("y").rendered(.glyph))
    }

    @MainActor
    func testAgentRowsFollowTheSameFocusGatesAsCommandButtons() {
        let list = ScreenShortcutContext.agent(focus: .list, detail: true, listNavigation: true, promptDigits: true)
        XCTAssertEqual(list.shortcuts, [.searchThreads, .newAgent, .previousThread, .nextThread, .answerOption, .openTerminal])
        let composer = ScreenShortcutContext.agent(focus: .composer, detail: true, listNavigation: false, promptDigits: false)
        XCTAssertEqual(composer.screen, .agentComposer)
        XCTAssertEqual(composer.shortcuts, [.searchThreads, .newAgent, .sendMessage, .interrupt])
        let prompt = ScreenShortcutContext.agent(focus: .promptAnswer, detail: true, listNavigation: false, promptDigits: false)
        XCTAssertEqual(prompt.shortcuts, [.searchThreads, .newAgent])
        let action = ScreenShortcutContext.agent(focus: .action, detail: true, listNavigation: false, promptDigits: true)
        XCTAssertEqual(action.shortcuts, [.searchThreads, .newAgent, .answerOption, .openTerminal, .interrupt])
        let search = ScreenShortcutContext.agent(focus: .search, detail: false, listNavigation: false, promptDigits: false)
        XCTAssertEqual(search.shortcuts, [.searchThreads, .newAgent, .openTerminal])
    }

    func testAgentCommandAndComposerAliasesArePinned() {
        let expected: [(ScreenShortcut, [KeyBinding])] = [
            (.searchThreads, [.cmd("f")]), (.newAgent, [.cmd("n")]),
            (.previousThread, [KeyBinding([], .up)]), (.nextThread, [KeyBinding([], .down)]),
            (.openTerminal, [KeyBinding([.command], .return)]), (.interrupt, [KeyBinding([], .escape)]),
            (.sendMessage, [KeyBinding([.command], .return), KeyBinding([.control], .return)]),
            (.answerOption, (1...9).map { KeyBinding([], .character(String($0))) })
        ]
        for (shortcut, bindings) in expected { XCTAssertEqual(shortcut.bindings, bindings) }
    }

    func testEveryChangesetLegendAliasRoutesThroughTheRealReviewPolicy() {
        let expected: [(ScreenShortcut, ChangesetReviewKey)] = [
            (.nextChange, .nextChange), (.previousChange, .previousChange), (.nextFile, .nextFile),
            (.previousFile, .previousFile), (.layout, .layout), (.fullFile, .fullFile),
            (.viewed, .viewed), (.comment, .comment), (.cancelComment, .escape)
        ]
        for (shortcut, action) in expected {
            for binding in shortcut.bindings {
                let key: String
                switch binding.key {
                case .character(let value): key = value
                case .up: key = "up"
                case .down: key = "down"
                case .escape: key = "escape"
                default: XCTFail("unexpected review key"); continue
                }
                XCTAssertEqual(ChangesetReviewKey.route(key, editing: false, modified: false, agentCenter: true), action)
                XCTAssertNil(ChangesetReviewKey.route(key, editing: false, modified: true, agentCenter: true))
                XCTAssertEqual(ChangesetReviewKey.route(key, editing: true, modified: false, agentCenter: true),
                               action == .escape ? .escape : nil)
                XCTAssertEqual(ChangesetReviewKey.route(key, editing: false, modified: false, agentCenter: false),
                               action == .comment ? nil : action)
            }
        }
    }

    func testReviewRowsRespectEditingReadOnlyAndLayoutCapabilities() {
        XCTAssertEqual(ScreenShortcutContext.changeset(editing: true, agentCenter: true, canSplit: true,
            hasFullFile: true, hasComment: true).shortcuts, [.cancelComment])
        XCTAssertEqual(ScreenShortcutContext.changeset(editing: false, agentCenter: false, canSplit: false,
            hasFullFile: false, hasComment: false).shortcuts,
            [.nextChange, .previousChange, .nextFile, .previousFile, .viewed])
        XCTAssertEqual(ScreenShortcutContext.changeset(editing: false, agentCenter: true, canSplit: true,
            hasFullFile: true, hasComment: true).shortcuts,
            [.nextChange, .previousChange, .nextFile, .previousFile, .layout, .fullFile, .viewed, .comment, .cancelComment])
    }

    func testFieldTablesDriveEveryListedNavigationKey() {
        let fixtures: [(ScreenShortcutContext.Screen, [(KeyEquivalent, EventModifiers, ScreenShortcut)])] = [
            (.find, [(.return, [], .nextMatch), (.return, [.shift], .previousMatch), (.escape, [], .dismiss)]),
            (.files, [(.tab, [], .completePath), (.upArrow, [], .previousItem), (.downArrow, [], .nextItem),
                      (.return, [], .openPath), (.escape, [], .cancelPath)]),
            (.palette, [(.upArrow, [], .previousItem), (.downArrow, [], .nextItem), (.return, [], .openSelection), (.escape, [], .dismiss)]),
            (.address, [(.upArrow, [], .previousItem), (.downArrow, [], .nextItem), (.return, [], .openSelection), (.escape, [], .dismiss)])
        ]
        for (screen, cases) in fixtures {
            let context = ScreenShortcutContext.standard(screen)
            for (key, modifiers, expected) in cases {
                XCTAssertEqual(context.route(key, modifiers: modifiers), expected)
            }
            XCTAssertEqual(context.routingKeys, Set(cases.map { $0.0 }))
            XCTAssertNil(context.route("x"))
            XCTAssertEqual(Set(cases.map { $0.2 }), Set(context.shortcuts))
        }
    }

    @MainActor
    func testAddressUIKitCommandsMatchTheLegend() {
        let field = ArtifactAddressTextField()
        let commands = field.keyCommands ?? []
        for shortcut in [ScreenShortcut.dismiss, .previousItem, .nextItem] {
            let binding = shortcut.bindings[0]
            XCTAssertTrue(commands.contains { $0.input == binding.key.keyCommandInput && $0.modifierFlags == binding.modifierFlags })
        }
    }

    func testContinuationLegendAgreesWithReclaimPolicy() {
        for binding in ScreenShortcut.takeBack.bindings {
            XCTAssertTrue(ContinuedElsewhereKeyPolicy.takesBack(key: ScreenShortcut.equivalent(binding.key),
                characters: "\r", modifiers: EventModifiers(binding.modifiers)))
        }
        XCTAssertTrue(ContinuedElsewhereKeyPolicy.takesBack(key: "a", characters: "a", modifiers: []))
        XCTAssertFalse(ContinuedElsewhereKeyPolicy.takesBack(key: .escape, characters: "", modifiers: []))
        XCTAssertFalse(ContinuedElsewhereKeyPolicy.takesBack(key: "a", characters: "a", modifiers: .command))
    }

    func testTerminalPageAliasesAndBothNotations() {
        XCTAssertEqual(ScreenShortcut.pageUp.bindings, [KeyBinding([], .pageUp), KeyBinding([.shift], .pageUp)])
        XCTAssertEqual(ScreenShortcut.pageDown.bindings, [KeyBinding([], .pageDown), KeyBinding([.shift], .pageDown)])
        XCTAssertEqual(TesseraTerminalHardwareKey.pageUp.escapeSequence, [0x1B, 0x5B, 0x35, 0x7E])
        XCTAssertEqual(TesseraTerminalHardwareKey.pageDown.escapeSequence, [0x1B, 0x5B, 0x36, 0x7E])
        for shortcut in ScreenShortcut.allCases {
            for notation in [ModifierNotation.glyph, .words] { XCTAssertFalse(shortcut.chord(notation).isEmpty) }
        }
    }

    @MainActor
    func testLatestContextIsWindowLocalAndContentUpdatesDoNotStealFocus() {
        let registry = ScreenShortcutContexts()
        let first = UIWindow(), second = UIWindow()
        first.isHidden = false; second.isHidden = false
        defer { first.isHidden = true; second.isHidden = true }
        let base = UIView(), overlay = UIView(), other = UIView()
        first.addSubview(base); first.addSubview(overlay); second.addSubview(other)
        let a = UUID(), b = UUID(), c = UUID()
        registry.activate(a, anchor: base, context: .standard(.agentList), activation: "list")
        registry.activate(b, anchor: overlay, context: .standard(.changeset))
        registry.activate(c, anchor: other, context: .standard(.palette))
        XCTAssertEqual(registry.current(in: first)?.screen, .changeset)
        XCTAssertEqual(registry.current(in: second)?.screen, .palette)
        registry.activate(a, anchor: base, context: .standard(.agentThread), activation: "list")
        XCTAssertEqual(registry.current(in: first)?.screen, .changeset)
        registry.activate(a, anchor: base, context: .standard(.agentComposer), activation: "composer")
        XCTAssertEqual(registry.current(in: first)?.screen, .agentComposer)
        registry.remove(a)
        XCTAssertEqual(registry.current(in: first)?.screen, .changeset)
        overlay.isHidden = true
        XCTAssertNil(registry.current(in: first))
        overlay.isHidden = false
        overlay.removeFromSuperview()
        XCTAssertNil(registry.current(in: first))
        XCTAssertNil(registry.current(in: nil))
    }

    @MainActor
    func testPaneThreadTitleAndChordRemainDiscoverableAndRemappable() throws {
        XCTAssertEqual(ShortcutAction.toggleAgentCenter.title, String(localized: "Agent Center · This Pane’s Thread"))
        XCTAssertEqual(ShortcutAction.toggleAgentCenter.defaultBinding, .cmdShift("a"))
        let store = try makeStore()
        store.setBinding(.cmdShift("z"), for: .toggleAgentCenter)
        let rows = ShortcutCheatSheet.sections(store: store, notation: .glyph).flatMap(\.rows)
        XCTAssertEqual(rows.first { $0.id == ShortcutAction.toggleAgentCenter.id }?.chord, KeyBinding.cmdShift("z").rendered(.glyph))
        store.setBinding(nil, for: .toggleAgentCenter)
        XCTAssertFalse(ShortcutCheatSheet.sections(store: store, notation: .glyph).flatMap(\.rows).contains { $0.id == ShortcutAction.toggleAgentCenter.id })
    }

    func testKeyboardInsetIgnoresFloatingAndHiddenKeyboardsAndClampsToWindow() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 400)
        XCTAssertEqual(ShortcutCheatSheet.keyboardInset(frame: CGRect(x: 0, y: 250, width: 800, height: 150), bounds: bounds, safeAreaBottom: 20), 130)
        XCTAssertEqual(ShortcutCheatSheet.keyboardInset(frame: CGRect(x: 300, y: 200, width: 250, height: 200), bounds: bounds, safeAreaBottom: 0), 0)
        XCTAssertEqual(ShortcutCheatSheet.keyboardInset(frame: CGRect(x: 0, y: 400, width: 800, height: 150), bounds: bounds, safeAreaBottom: 0), 0)
        XCTAssertEqual(ShortcutCheatSheet.keyboardInset(frame: CGRect(x: 0, y: -100, width: 800, height: 500), bounds: bounds, safeAreaBottom: 0), 400)
    }

    @MainActor
    func testFocusedChildWinsEitherInitialMountOrderAndDismissalRestoresRoot() {
        for rootFirst in [true, false] {
            let contexts = ScreenShortcutContexts(), window = UIWindow()
            window.isHidden = false
            defer { window.isHidden = true }
            let parent = UIView(), child = UIView(), parentID = UUID(), childID = UUID()
            window.addSubview(parent); window.addSubview(child)
            if rootFirst { contexts.activate(parentID, anchor: parent, context: .standard(.artifacts), fallback: true) }
            contexts.activate(childID, anchor: child, context: .standard(.changeset))
            if !rootFirst { contexts.activate(parentID, anchor: parent, context: .standard(.artifacts), fallback: true) }
            XCTAssertEqual(contexts.current(in: window)?.screen, .changeset)
            contexts.remove(childID)
            XCTAssertEqual(contexts.current(in: window)?.screen, .artifacts)
        }
    }

    @MainActor
    func testPresentedControllerFiltersBehindSheetContexts() {
        let contexts = ScreenShortcutContexts(), window = UIWindow()
        let root = ShortcutPresentationFixture(), modal = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
        let base = UIView(), front = UIView(), baseID = UUID(), frontID = UUID()
        root.view.addSubview(base); modal.view.addSubview(front)
        contexts.activate(baseID, anchor: base, context: .standard(.agentThread), fallback: true)
        XCTAssertEqual(contexts.current(in: window)?.screen, .agentThread)
        root.shown = modal
        XCTAssertNil(contexts.current(in: window))
        // A presented controller's content is installed in the same source window.
        window.addSubview(modal.view)
        contexts.activate(frontID, anchor: front, context: .standard(.address))
        XCTAssertEqual(contexts.current(in: window)?.screen, .address)
        contexts.remove(frontID); modal.view.removeFromSuperview(); root.shown = nil
        XCTAssertEqual(contexts.current(in: window)?.screen, .agentThread)
    }

    @MainActor
    func testQuickOpenPopoverPublishesFilesCommandsInsidePresentation() {
        let contexts = ScreenShortcutContexts(), window = UIWindow()
        let root = ShortcutPresentationFixture(), popover = UIViewController()
        window.rootViewController = root; window.isHidden = false
        defer { window.isHidden = true }
        let panel = UIView(), field = UIView(), panelID = UUID(), fieldID = UUID()
        root.view.addSubview(panel)
        contexts.activate(panelID, anchor: panel, context: .standard(.files))
        XCTAssertEqual(contexts.current(in: window), .standard(.files)) // compact inline field
        root.shown = popover
        XCTAssertNil(contexts.current(in: window))
        window.addSubview(popover.view); popover.view.addSubview(field)
        contexts.activate(fieldID, anchor: field, context: .standard(.files))
        XCTAssertEqual(contexts.current(in: window), .standard(.files))
        XCTAssertEqual(contexts.current(in: window)?.shortcuts, [.completePath, .previousItem, .nextItem, .openPath, .cancelPath])
        contexts.remove(fieldID); popover.view.removeFromSuperview(); root.shown = nil
        XCTAssertEqual(contexts.current(in: window), .standard(.files))
    }

    @MainActor
    private func makeStore() throws -> ShortcutStore {
        let suite = "tessera.shortcut-cheat-sheet-tests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return ShortcutStore(defaults: defaults)
    }
}

@MainActor
private final class DetectorRig {
    let clock = ManualHoldClock()
    var allowed = true
    var events: [String] = []
    lazy var detector = CommandHoldDetector(
        schedule: { [unowned self] delay, work in clock.schedule(after: delay, work) },
        isAllowed: { [weak self] in self?.allowed == true },
        onShow: { [weak self] in self?.events.append("show") },
        onHide: { [weak self] in self?.events.append("hide") }
    )
}

@MainActor
private final class ManualHoldClock {
    private final class Job {
        let deadline: TimeInterval
        let work: @MainActor () -> Void
        var cancelled = false
        init(deadline: TimeInterval, work: @escaping @MainActor () -> Void) {
            self.deadline = deadline
            self.work = work
        }
    }
    private var now: TimeInterval = 0
    private var jobs: [Job] = []

    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> (() -> Void) {
        let job = Job(deadline: now + delay, work: work)
        jobs.append(job)
        return { job.cancelled = true }
    }

    func advance(by interval: TimeInterval, includingCancelled: Bool = false) {
        now += interval
        let ready = jobs.filter { $0.deadline <= now }
        jobs.removeAll { $0.deadline <= now }
        for job in ready where includingCancelled || !job.cancelled { job.work() }
    }
}

@MainActor
private final class ShortcutPresentationFixture: UIViewController {
    var shown: UIViewController?
    override var presentedViewController: UIViewController? { shown }
}
