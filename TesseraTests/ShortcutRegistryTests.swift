import XCTest
import UIKit
@testable import Tessera

/// `TesseraTerminalContainer.keyCommands` used to be a hand-written list. It is
/// now generated from `ShortcutAction` + `ShortcutStore`, which is what makes
/// remapping possible — and which is exactly the kind of refactor that can
/// quietly change behavior for users who never open the editor.
///
/// This suite pins the shipped defaults against the literal list they replaced,
/// including `wantsPriorityOverSystemBehavior`, whose loss would only show up
/// as "the shortcut stops firing while the terminal has focus".
final class ShortcutRegistryTests: XCTestCase {

    /// The pre-refactor list, transcribed from the commit that removed it.
    /// (input, command-modifier flags, wantsPriority)
    private static let shipped: [ShortcutAction: (String, UIKeyModifierFlags, Bool)] = [
        .findOpen:            ("f", [.command], false),
        .findNext:            ("g", [.command], false),
        .findPrevious:        ("g", [.command, .shift], false),
        .quickSwitchPalette:  ("k", [.command], false),
        .previousSession:     ("k", [.command, .shift], true),
        .nextSession:         ("j", [.command, .shift], true),
        .openSettings:        (",", [.command], false),
        .refreshTerminal:     ("r", [.command], true),
        .toggleAgentCenter:   ("a", [.command, .shift], true),
        .toggleArtifacts:     ("b", [.command, .shift], true),
        .toggleFilesPanel:    ("e", [.command, .shift], true),
        .tmuxNewWindow:       ("t", [.command], false),
        .tmuxCloseWindow:     ("w", [.command, .shift], false),
        .tmuxPreviousWindow:  ("[", [.command, .shift], false),
        .tmuxNextWindow:      ("]", [.command, .shift], false),
        .paneSplitSideBySide: ("d", [.command], true),
        .paneSplitStacked:    ("d", [.command, .shift], true),
        .panePrevious:        ("[", [.command], true),
        .paneNext:            ("]", [.command], true),
        .paneZoom:            ("\r", [.command, .shift], true),
        .tmuxSelectWindow:    ("1", [.command], false),
        // Not on the terminal container — registered by ContentView / the host
        // editor, but their chords must survive the move too.
        .newHost:             ("n", [.command], false),
        .connect:             ("\r", [.command], false),
        // The artifacts browser's, live only while it holds the keyboard.
        // A terminal relays them with priority beside a focused Duo pane.
        .browserNewTab:       ("t", [.command], true),
        .browserEditAddress:  ("l", [.command], true),
        .browserReload:       ("r", [.command], true),
        .browserBack:         ("[", [.command], true),
        .browserForward:      ("]", [.command], true),
        .browserCloseTab:     ("w", [.command, .shift], true),
        .browserReopenTab:    ("t", [.command, .shift], true),
        .browserPreviousTab:  ("[", [.command, .shift], true),
        .browserNextTab:      ("]", [.command, .shift], true),
        .browserSelectTab:    ("1", [.command], true),
        .browserTabOverview:  ("\\", [.command, .shift], true),
        .browserFind:         ("f", [.command], true),
        .browserShareFile:    ("s", [.command, .shift], true),
    ]

    func testEveryActionHasAShippedExpectation() {
        XCTAssertEqual(
            Set(Self.shipped.keys),
            Set(ShortcutAction.allCases.filter { $0.defaultBinding != nil }),
            "a new bindable action needs a line in this table, or the refactor guard has a hole"
        )
    }

    func testDefaultBindingsMatchTheListTheyReplaced() throws {
        for (action, expected) in Self.shipped {
            let binding = try XCTUnwrap(action.defaultBinding)
            XCTAssertEqual(
                binding.key.keyCommandInput, expected.0,
                "\(action.rawValue) input changed"
            )
            XCTAssertEqual(
                binding.modifierFlags, expected.1,
                "\(action.rawValue) modifiers changed"
            )
            XCTAssertEqual(
                action.wantsPriorityOverSystemBehavior, expected.2,
                "\(action.rawValue) lost or gained wantsPriorityOverSystemBehavior"
            )
        }
    }

    /// Two actions sharing a chord where both can be live means one of them
    /// silently never fires. The shipped set must be conflict-free; ⌘1–9 is
    /// excluded because it is nine commands generated from one binding. The
    /// browser's chords are Safari's and repeat the terminal's on purpose:
    /// they are never live together (`ShortcutSurface`).
    func testShippedDefaultsAreConflictFree() {
        var seen: [KeyBinding: ShortcutAction] = [:]
        for action in ShortcutAction.allCases where !action.isDigitBlock && action.surface != .browser {
            guard let binding = action.defaultBinding else { continue }
            if let other = seen[binding] {
                // ⌘↩ is deliberately shared: connect lives on the host editor,
                // zoom pane on a mounted grid — they can't be on screen at once.
                let allowed: Set<ShortcutAction> = [.connect, .paneZoom]
                XCTAssertTrue(
                    allowed.contains(action) && allowed.contains(other),
                    "\(action.rawValue) collides with \(other.rawValue) on \(binding.rendered(.glyph))"
                )
                continue
            }
            seen[binding] = action
        }
        var browser: [KeyBinding: ShortcutAction] = [:]
        for action in ShortcutAction.browserActions where !action.isDigitBlock {
            guard let binding = action.defaultBinding else { continue }
            XCTAssertNil(browser[binding], "\(action.rawValue) collides with \(browser[binding]?.rawValue ?? "")")
            browser[binding] = action
            XCTAssertFalse(seen[binding].map { $0.surface.overlaps(.browser) } ?? false,
                           "\(action.rawValue) collides with an app-wide chord")
        }
    }

    // MARK: - Hidden-button chords (SwiftUI `.keyboardShortcut`)

    /// Six actions also use SwiftUI: ⌘N, ⌘K, ⌘⇧A, ⌘⇧B and ⌘, live on
    /// hidden buttons in `ContentView` (they must work when no terminal holds
    /// first responder) and ⌘↩ lives on the host editor's connect button. Two of
    /// them — `newHost` and `connect` — have *no* selector on the terminal
    /// container, so those buttons are the whole registration.
    ///
    /// They were left written out as literals after the keymap landed, which
    /// made their editor rows record-and-persist-but-do-nothing. The bridge
    /// below is what routes them through the store; if it stops answering for
    /// one of these chords, that row silently goes inert again.
    private static let hiddenButtonActions: [ShortcutAction] = [
        .newHost, .quickSwitchPalette, .toggleAgentCenter, .toggleArtifacts, .openSettings, .connect,
    ]

    func testHiddenButtonChordsBridgeToSwiftUIKeyEquivalents() {
        // The literals these replaced, transcribed from the call sites.
        let expected: [ShortcutAction: (Character, Set<KeyToken>)] = [
            .newHost:            ("n", [.command]),
            .quickSwitchPalette: ("k", [.command]),
            .toggleAgentCenter:  ("a", [.command, .shift]),
            .toggleArtifacts:    ("b", [.command, .shift]),
            .openSettings:       (",", [.command]),
            .connect:            ("\r", [.command]),
        ]
        XCTAssertEqual(Set(expected.keys), Set(Self.hiddenButtonActions))

        for (action, want) in expected {
            let bridge = action.defaultBinding?.keyEquivalent
            XCTAssertNotNil(
                bridge,
                "\(action.rawValue) has no KeyEquivalent, so its hidden button would attach no chord"
            )
            XCTAssertEqual(bridge?.character, want.0, "\(action.rawValue) character")
            XCTAssertEqual(bridge?.modifiers, want.1, "\(action.rawValue) modifiers")
        }
    }

    func testArtifactsDefaultIsGlobalUniqueAndNotReservedBySystem() throws {
        let action = ShortcutAction.toggleArtifacts
        let binding = try XCTUnwrap(action.defaultBinding)
        XCTAssertEqual(binding, .cmdShift("b"))
        XCTAssertEqual(action.group, .global)
        XCTAssertEqual(action.availability, .always)
        XCTAssertTrue(action.wantsPriorityOverSystemBehavior)
        XCTAssertTrue(ShortcutAction.terminalActions.contains(action))
        XCTAssertNil(KeyBinding.reservedBySystem[binding])
        XCTAssertEqual(ShortcutAction.allCases.filter { $0.defaultBinding == binding }, [action])
        let global = ShortcutAction.actions(in: .global)
        let agentsIndex = try XCTUnwrap(global.firstIndex(of: .toggleAgentCenter))
        XCTAssertEqual(global[agentsIndex + 1], .toggleArtifacts)
    }

    @MainActor
    func testArtifactsSelectorHasAConcreteTerminalHandler() throws {
        let selector = try XCTUnwrap(TesseraTerminalContainer.shortcutSelector(for: .toggleArtifacts))
        XCTAssertEqual(selector, #selector(TesseraTerminalContainer.openArtifacts))
        let container = TesseraTerminalContainer(frame: .zero)
        XCTAssertTrue(container.responds(to: selector))
        XCTAssertTrue(container.canPerformAction(selector, withSender: nil))
    }

    /// A rebind has to reach the hidden buttons, and an unbind has to *release*
    /// the shipped chord rather than leaving it in effect alongside the new one.
    @MainActor
    func testHiddenButtonChordsFollowTheStore() {
        let defaults = makeScratchDefaults("shortcut-store-test")
        let store = ShortcutStore(defaults: defaults)

        for action in Self.hiddenButtonActions {
            XCTAssertEqual(
                StoredShortcut.binding(action, in: store),
                action.defaultBinding,
                "\(action.rawValue) must start on its shipped chord"
            )

            store.setBinding(.cmd("y"), for: action)
            XCTAssertEqual(
                StoredShortcut.binding(action, in: store)?.keyEquivalent?.character,
                "y",
                "\(action.rawValue) rebind never reached the hidden button"
            )

            store.setBinding(nil, for: action)
            XCTAssertNil(
                StoredShortcut.binding(action, in: store),
                "\(action.rawValue) unbind must release the chord, not keep the old one"
            )
        }
    }

    /// No store injected (previews, harnesses, tests) keeps the shipped chords,
    /// matching `TesseraTerminalContainer.resolvedBinding`.
    @MainActor
    func testHiddenButtonChordsFallBackToDefaultsWithoutAStore() {
        for action in Self.hiddenButtonActions {
            XCTAssertEqual(
                StoredShortcut.binding(action, in: nil),
                action.defaultBinding
            )
        }
    }

    @MainActor
    func testWindowMoveActionsAreAssignableWithoutDefaultChord() {
        let defaults = makeScratchDefaults("window-move-shortcuts")
        let store = ShortcutStore(defaults: defaults)
        for action in [ShortcutAction.tmuxMoveWindowLeft, .tmuxMoveWindowRight] {
            XCTAssertNil(store.binding(for: action))
            XCTAssertEqual(action.availability, .tmuxAttached)
            store.setBinding(.cmdShift("m"), for: action)
            XCTAssertEqual(ShortcutStore(defaults: defaults).binding(for: action), .cmdShift("m"))
            store.resetToDefault(action)
            XCTAssertNil(store.binding(for: action))
        }
    }

    // MARK: - Store semantics

    @MainActor
    func testOverridesRoundTripAndRestoreCleanly() {
        let defaults = makeScratchDefaults("shortcut-store-test")
        let store = ShortcutStore(defaults: defaults)

        XCTAssertEqual(store.binding(for: .toggleFilesPanel), .cmdShift("e"))
        XCTAssertFalse(store.isCustomized(.toggleFilesPanel))

        store.setBinding(KeyBinding([.command, .option], .character("f")), for: .toggleFilesPanel)
        XCTAssertTrue(store.isCustomized(.toggleFilesPanel))

        // Survives a reload from the same defaults.
        let reloaded = ShortcutStore(defaults: defaults)
        XCTAssertEqual(
            reloaded.binding(for: .toggleFilesPanel),
            KeyBinding([.command, .option], .character("f"))
        )

        reloaded.resetToDefault(.toggleFilesPanel)
        XCTAssertEqual(reloaded.binding(for: .toggleFilesPanel), .cmdShift("e"))
        XCTAssertFalse(reloaded.isCustomized(.toggleFilesPanel))
    }

    /// Setting a binding back to the shipped chord must *stop storing it*, not
    /// store it as an override — otherwise a future default change would never
    /// reach a user who once round-tripped that row.
    @MainActor
    func testReassigningTheDefaultChordStopsStoringAnOverride() {
        let defaults = makeScratchDefaults("shortcut-store-test")
        let store = ShortcutStore(defaults: defaults)

        store.setBinding(.cmd("y"), for: .tmuxNewWindow)
        XCTAssertTrue(store.isCustomized(.tmuxNewWindow))

        store.setBinding(.cmd("t"), for: .tmuxNewWindow)
        XCTAssertFalse(store.isCustomized(.tmuxNewWindow))
        XCTAssertEqual(store.changedCount, 0)
    }

    /// "Deliberately unbound" has to survive a reload distinctly from "never
    /// touched", or a cleared shortcut silently comes back on next launch.
    @MainActor
    func testAnExplicitUnbindSurvivesReload() {
        let defaults = makeScratchDefaults("shortcut-store-test")
        let store = ShortcutStore(defaults: defaults)

        store.setBinding(nil, for: .refreshTerminal)
        XCTAssertNil(store.binding(for: .refreshTerminal))

        let reloaded = ShortcutStore(defaults: defaults)
        XCTAssertNil(reloaded.binding(for: .refreshTerminal))
        XCTAssertTrue(reloaded.isCustomized(.refreshTerminal))
    }

    @MainActor
    func testRegularMoreMenuKeepsItsPublishedActionAndRefreshesCallbacks() throws {
        let inputs = SessionMoreMenu.Inputs(
            tmuxIsDegraded: false, tunnels: nil, showsContinuity: true
        )
        var opened = ""
        func actions(for title: String) -> SessionMoreMenu.Actions {
            .init(showStatus: {}, openSwitcher: { opened = title }, showTunnels: {},
                  showContinuity: {}, goHome: {})
        }
        let update = SessionMoreMenuUpdate(inputs: inputs, actions: actions(for: "before"))
        let menu = SessionMoreMenu.makeMenu(inputs, update)
        let presentedAction = try XCTUnwrap(menu.children.compactMap { $0 as? UIAction }.first {
            $0.accessibilityIdentifier == "session-more-switch"
        })

        // The title can change what the switcher opens while More's rows stay the same.
        XCTAssertFalse(update.update(inputs: inputs, actions: actions(for: "after")))
        UIControl().sendAction(presentedAction)
        XCTAssertEqual(opened, "after")
    }

    @MainActor
    func testRegularMoreMenuRefreshesWhenItsRowsOrTunnelStateChange() {
        func inputs(degraded: Bool = false, tunnels: SessionMoreMenu.Tunnels? = nil,
                    continuity: Bool = true) -> SessionMoreMenu.Inputs {
            .init(tmuxIsDegraded: degraded, tunnels: tunnels, showsContinuity: continuity)
        }
        let update = SessionMoreMenuUpdate(inputs: inputs(), actions: ())

        XCTAssertTrue(update.update(inputs: inputs(degraded: true), actions: ()))
        XCTAssertTrue(update.update(inputs: inputs(degraded: true, tunnels: .init(hasError: false, serving: false)), actions: ()))
        XCTAssertTrue(update.update(inputs: inputs(degraded: true, tunnels: .init(hasError: false, serving: true)), actions: ()))
        let error = SessionMoreMenu.Tunnels(hasError: true, serving: true)
        XCTAssertTrue(update.update(inputs: inputs(degraded: true, tunnels: error), actions: ()))
        XCTAssertFalse(update.update(
            inputs: inputs(degraded: true, tunnels: .init(hasError: true, serving: false)), actions: ()
        ), "Serving changes behind an existing error leave the same pip and spoken value")
        XCTAssertTrue(update.update(inputs: inputs(degraded: true, tunnels: error, continuity: false), actions: ()))
    }

    @MainActor
    func testCompactMoreMenuRefreshesOnlyForControlsInOverflow() {
        func inputs(_ overflow: [String], degraded: Bool = false, isPeer: Bool = false,
                    serving: Int = 0) -> SessionCompactMoreMenu.Inputs {
            .init(overflow: overflow, tmuxIsDegraded: degraded, isPeer: isPeer, servingCount: serving,
                  sessionIsActive: true, newWindowShortcut: .cmd("t"))
        }
        let update = SessionMoreMenuUpdate(inputs: inputs(["disconnect"]), actions: ())
        XCTAssertFalse(update.update(
            inputs: inputs(["disconnect"], degraded: true, isPeer: true, serving: 1), actions: ()
        ))

        let overflow = ["new", "find", "tunnels", "disconnect"]
        XCTAssertTrue(update.update(inputs: inputs(overflow), actions: ()))
        XCTAssertTrue(update.update(inputs: inputs(overflow, degraded: true), actions: ()))
        XCTAssertTrue(update.update(inputs: inputs(overflow, degraded: true, isPeer: true), actions: ()))
        XCTAssertTrue(update.update(inputs: inputs(overflow, degraded: true, isPeer: true, serving: 1), actions: ()))
    }

    @MainActor
    func testCompactNewWindowShortcutBelongsToSelectedSession() throws {
        let binding = KeyBinding.cmdShift("y")
        let actions = SessionCompactMoreMenu.Actions(
            newWindow: {}, toggleFind: {}, showTunnels: {}, showContinuity: {}, disconnect: {}
        )
        for selected in [false, true] {
            let inputs = SessionCompactMoreMenu.Inputs(
                overflow: ["new"], tmuxIsDegraded: false, isPeer: false, servingCount: 0,
                sessionIsActive: selected, newWindowShortcut: binding
            )
            XCTAssertEqual(inputs.newWindowShortcut, selected ? binding : nil)
            let update = SessionMoreMenuUpdate(inputs: inputs, actions: actions)
            let row = try XCTUnwrap(SessionCompactMoreMenu.makeMenu(inputs, update).children.first as? UIAction)
            XCTAssertEqual(row.subtitle, selected ? binding.rendered(.glyph) : nil)
        }
    }

    /// A tab's hint must name the digit that reaches it. The last of three
    /// windows once read ⌘9 — true, but ⌘3 is its own digit and the one
    /// the rest of the strip's numbering promises.
    func testWindowShortcutHintPrefersTheWindowsOwnDigit() {
        func hints(_ count: Int) -> [Int?] {
            (1...count).map { TmuxWindowShortcutHint.digit(forPosition: $0, windowCount: count) }
        }
        XCTAssertEqual(hints(1), [1])
        XCTAssertEqual(hints(3), [1, 2, 3])
        XCTAssertEqual(hints(9), [1, 2, 3, 4, 5, 6, 7, 8, 9])
        XCTAssertEqual(hints(11), [1, 2, 3, 4, 5, 6, 7, 8, nil, nil, 9])
        XCTAssertNil(TmuxWindowShortcutHint.digit(forPosition: 0, windowCount: 3))
        XCTAssertNil(TmuxWindowShortcutHint.digit(forPosition: 4, windowCount: 3))
    }

    func testWindowShortcutHintRequiresKeyboardAndBinding() {
        let bindings: [KeyBinding?] = [
            .cmd("1"), nil, KeyBinding([.control, .shift], .character("1")),
        ]
        let cases: [(position: Int, windowCount: Int, digit: String?)] = [
            (1, 0, nil), (0, 3, nil), (1, 1, "1"), (3, 3, "3"), (4, 3, nil),
            (8, 11, "8"), (9, 9, "9"), (9, 11, nil), (10, 11, nil), (11, 11, "9"),
        ]

        for keyboardAttached in [false, true] {
            for binding in bindings {
                for (position, windowCount, digit) in cases {
                    let hint = TmuxWindowShortcutHint.chord(
                        forPosition: position,
                        windowCount: windowCount,
                        keyboardAttached: keyboardAttached,
                        binding: binding
                    )
                    let expected: KeyBinding?
                    if keyboardAttached, let binding, let digit {
                        expected = KeyBinding(binding.modifiers, .character(digit))
                    } else {
                        expected = nil
                    }
                    XCTAssertEqual(hint, expected, "Position \(position) of \(windowCount), keyboard attached: \(keyboardAttached)")
                }
            }
        }
    }

    func testWindowShortcutHintRendersRemappedModifiersInBothNotations() throws {
        let hint = try XCTUnwrap(TmuxWindowShortcutHint.chord(
            forPosition: 3,
            windowCount: 3,
            keyboardAttached: true,
            binding: KeyBinding([.control, .shift], .character("1"))
        ))

        XCTAssertEqual(hint.rendered(.glyph), "⌃⇧3")
        XCTAssertEqual(hint.rendered(.words), "ctrl-shift-3")
    }
}

extension XCTestCase {
    /// A throwaway defaults suite that deletes itself when the test ends.
    ///
    /// Unit tests are hosted inside Tessera, so every `UserDefaults(suiteName:)`
    /// writes a real plist into the app container's Preferences directory. A
    /// unique suite name per test keeps runs isolated but leaves the file
    /// behind — on a long-lived simulator they pile up in the thousands.
    func makeScratchDefaults(_ label: String) -> UserDefaults {
        let suite = "\(label)-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
}
