// Tessera/Keyboard/ShortcutAction.swift
// The catalog of app actions a keyboard shortcut can be bound to.
//
// These facts used to live in three places that had to agree by hand: the
// `UIKeyCommand` list in TesseraTerminalView, the availability gates in its
// `canPerformAction`, and a hard-coded legend in KeyboardSettingsView. The
// legend is now a projection of this registry rather than a copy of it, which
// is what makes remapping possible at all.
//
// The doc comments on each case carry the *reason* a default chord is what it
// is. Several are the record of chords that were tried and failed on device —
// deleting them invites re-trying ⌃Tab.
import Foundation

/// When a bound action is live. Mirrors the gates in
/// `TesseraTerminalContainer.canPerformAction`.
enum ShortcutAvailability: Equatable {
    /// Always active while a session holds first responder.
    case always
    /// Only while a tmux session is attached.
    case tmuxAttached
    /// Only once the focused window holds more than one pane.
    case multiplePanes
    /// iPad only — iPhone exposes the action in the bar instead.
    case padOnly
    /// Lives on the host editor, not the terminal.
    case hostEditor
    /// Only while the artifacts browser has keyboard focus: its page is on
    /// screen, or the user last touched a Duo context pane showing it.
    case artifactsBrowser
}

/// Where a chord is live. Two actions conflict only when their scopes can
/// be live at once: the browser's ⌘T and tmux's ⌘T never are, because a
/// focused terminal keeps its chords and a focused browser takes them.
enum ShortcutSurface: Equatable {
    /// Everywhere, including over the terminal and the browser.
    case app
    case terminal
    case browser
    case hostEditor

    func overlaps(_ other: ShortcutSurface) -> Bool {
        self == other || self == .app || other == .app
    }
}

enum ShortcutGroup: String, CaseIterable, Identifiable {
    case global, sessions, find, tmux, panes, artifacts, custom
    var id: String { rawValue }

    /// Resolved eagerly with `String(localized:)`: the callers uppercase it,
    /// search it, and interpolate it into VoiceOver labels, so it has to be a
    /// `String` — but every literal still sits at an extraction point.
    var title: String {
        switch self {
        case .global:   return String(localized: "Global")
        case .sessions: return String(localized: "Sessions")
        case .find:     return String(localized: "Find in Scrollback")
        case .tmux:     return String(localized: "tmux")
        case .panes:    return String(localized: "Panes")
        case .artifacts: return String(localized: "Artifacts Browser")
        case .custom:   return String(localized: "Custom")
        }
    }
}

enum ShortcutAction: String, CaseIterable, Identifiable, Codable {
    // global
    case newHost
    case quickSwitchPalette
    case openSettings
    case toggleAgentCenter
    case toggleArtifacts
    // sessions
    case previousSession
    case nextSession
    case toggleFilesPanel
    case refreshTerminal
    case connect
    // find
    case findOpen
    case findNext
    case findPrevious
    // tmux
    case tmuxNewWindow
    case tmuxCloseWindow
    case tmuxPreviousWindow
    case tmuxNextWindow
    case tmuxSelectWindow
    case tmuxMoveWindowLeft
    case tmuxMoveWindowRight
    // panes
    case paneSplitSideBySide
    case paneSplitStacked
    case panePrevious
    case paneNext
    case paneZoom
    // artifacts browser: live while it has keyboard focus, where they take
    // the same chords from the terminal (see `ShortcutSurface`).
    case browserNewTab
    case browserEditAddress
    case browserReload
    case browserBack
    case browserForward
    case browserCloseTab
    case browserReopenTab
    case browserPreviousTab
    case browserNextTab
    case browserSelectTab
    case browserTabOverview
    case browserFind
    case browserShareFile

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newHost:             return String(localized: "New Host")
        case .quickSwitchPalette:  return String(localized: "Quick-Switch Palette")
        case .openSettings:        return String(localized: "Settings")
        case .toggleAgentCenter:   return String(localized: "Agent Center · This Pane’s Thread")
        case .toggleArtifacts:     return String(localized: "Toggle Artifacts")
        case .previousSession:     return String(localized: "Previous Session")
        case .nextSession:         return String(localized: "Next Session")
        case .toggleFilesPanel:    return String(localized: "Toggle Files Panel")
        case .refreshTerminal:     return String(localized: "Refresh Terminal")
        case .connect:             return String(localized: "Connect")
        case .findOpen:            return String(localized: "Open Find Bar")
        case .findNext:            return String(localized: "Next Match")
        case .findPrevious:        return String(localized: "Previous Match")
        case .tmuxNewWindow:       return String(localized: "New Window")
        case .tmuxCloseWindow:     return String(localized: "Close Pane / Window")
        case .tmuxPreviousWindow:  return String(localized: "Previous Window")
        case .tmuxNextWindow:      return String(localized: "Next Window")
        case .tmuxSelectWindow:    return String(localized: "Jump to Window 1–8 / Last")
        case .tmuxMoveWindowLeft:  return String(localized: "Move Window Left")
        case .tmuxMoveWindowRight: return String(localized: "Move Window Right")
        case .paneSplitSideBySide: return String(localized: "Split Side-by-Side")
        case .paneSplitStacked:    return String(localized: "Split Stacked")
        case .panePrevious:        return String(localized: "Previous Pane")
        case .paneNext:            return String(localized: "Next Pane")
        case .paneZoom:            return String(localized: "Zoom Pane")
        case .browserNewTab:       return String(localized: "New Tab")
        case .browserEditAddress:  return String(localized: "Edit Address")
        case .browserReload:       return String(localized: "Reload")
        case .browserBack:         return String(localized: "Back")
        case .browserForward:      return String(localized: "Forward")
        case .browserCloseTab:     return String(localized: "Close Tab")
        case .browserReopenTab:    return String(localized: "Reopen Closed Tab")
        case .browserPreviousTab:  return String(localized: "Previous Tab")
        case .browserNextTab:      return String(localized: "Next Tab")
        case .browserSelectTab:    return String(localized: "Jump to Tab 1–8 / Last")
        case .browserTabOverview:  return String(localized: "Tab Overview")
        case .browserFind:         return String(localized: "Find in Page")
        case .browserShareFile:    return String(localized: "Share File")
        }
    }

    var detail: String? {
        switch self {
        case .newHost:            return String(localized: "Opens the host editor from anywhere")
        case .quickSwitchPalette: return String(localized: "Jump to Any Session or Host")
        case .toggleArtifacts:    return String(localized: "Every tab from every session; again goes back to where you were")
        case .findNext, .findPrevious: return String(localized: "Works with the find bar closed")
        case .refreshTerminal:    return String(localized: "iPad only — the terminal bar no longer carries a refresh button")
        case .connect:            return String(localized: "Host editor only")
        case .tmuxCloseWindow:
            return String(localized: "⌘W is claimed by Stage Manager, so the default is ⇧⌘W")
        case .tmuxSelectWindow, .browserSelectTab:
            return String(localized: "A nine-key block sharing one action — remapping changes the modifier, not the digits")
        case .browserCloseTab:
            return String(localized: "⌘W is claimed by Stage Manager, so the default is ⇧⌘W")
        case .browserFind:
            return String(localized: "Web pages only")
        case .browserShareFile:
            return String(localized: "Files with a complete downloaded copy")
        default: return nil
        }
    }

    var group: ShortcutGroup {
        switch self {
        case .newHost, .quickSwitchPalette, .openSettings, .toggleAgentCenter, .toggleArtifacts:
            return .global
        case .previousSession, .nextSession, .toggleFilesPanel, .refreshTerminal, .connect:
            return .sessions
        case .findOpen, .findNext, .findPrevious:
            return .find
        case .tmuxNewWindow, .tmuxCloseWindow, .tmuxPreviousWindow, .tmuxNextWindow, .tmuxSelectWindow, .tmuxMoveWindowLeft, .tmuxMoveWindowRight:
            return .tmux
        case .paneSplitSideBySide, .paneSplitStacked, .panePrevious, .paneNext, .paneZoom:
            return .panes
        case .browserNewTab, .browserEditAddress, .browserReload, .browserBack, .browserForward,
             .browserCloseTab, .browserReopenTab, .browserPreviousTab, .browserNextTab,
             .browserSelectTab, .browserTabOverview, .browserFind, .browserShareFile:
            return .artifacts
        }
    }

    var surface: ShortcutSurface {
        switch group {
        case .global: return .app
        case .artifacts: return .browser
        case .sessions, .find, .tmux, .panes, .custom: return availability == .hostEditor ? .hostEditor : .terminal
        }
    }

    var availability: ShortcutAvailability {
        switch self {
        case .refreshTerminal: return .padOnly
        case .connect:         return .hostEditor
        case .tmuxNewWindow, .tmuxCloseWindow, .tmuxPreviousWindow,
             .tmuxNextWindow, .tmuxSelectWindow, .tmuxMoveWindowLeft, .tmuxMoveWindowRight, .paneSplitSideBySide, .paneSplitStacked:
            return .tmuxAttached
        case .panePrevious, .paneNext, .paneZoom:
            return .multiplePanes
        case _ where group == .artifacts:
            return .artifactsBrowser
        default:
            return .always
        }
    }

    /// `⌘1–⌘9` is nine `UIKeyCommand`s sharing one action, so the stored
    /// binding names only the modifier and the editor remaps the block.
    var isDigitBlock: Bool { self == .tmuxSelectWindow || self == .browserSelectTab }

    /// The shipped chord. Changing one of these changes what "restore defaults"
    /// means, so the reasons live here rather than in a commit message.
    var defaultBinding: KeyBinding? {
        switch self {
        case .newHost:            return .cmd("n")
        case .quickSwitchPalette: return .cmd("k")
        case .openSettings:       return KeyBinding([.command], .character(","))
        case .toggleAgentCenter:  return .cmdShift("a")
        case .toggleArtifacts:    return .cmdShift("b")
        // ⌘⇧K/⌘⇧J rather than ⌃Tab or ⌘⌥[: the focus engine eats Tab-family
        // keys, and ⌥ remaps punctuation so a command for "[" never matches.
        case .previousSession:    return .cmdShift("k")
        case .nextSession:        return .cmdShift("j")
        case .toggleFilesPanel:   return .cmdShift("e")
        case .refreshTerminal:    return .cmd("r")
        case .connect:            return KeyBinding([.command], .return)
        case .findOpen:           return .cmd("f")
        case .findNext:           return .cmd("g")
        case .findPrevious:       return .cmdShift("g")
        case .tmuxNewWindow:      return .cmd("t")
        // ⇧⌘W, not ⌘W — Stage Manager closes the scene on ⌘W.
        case .tmuxCloseWindow:    return .cmdShift("w")
        case .tmuxPreviousWindow: return .cmdShift("[")
        case .tmuxNextWindow:     return .cmdShift("]")
        case .tmuxSelectWindow:   return KeyBinding([.command], .character("1"))
        // Assignable without claiming an unverified iPadOS system chord.
        case .tmuxMoveWindowLeft, .tmuxMoveWindowRight: return nil
        case .paneSplitSideBySide: return .cmd("d")
        case .paneSplitStacked:    return .cmdShift("d")
        // Bare ⌘[/⌘] cycle panes (iTerm2 parity — pane switching is the
        // high-frequency action), which is why session switching moved to
        // ⌘⇧K/⌘⇧J.
        case .panePrevious:        return .cmd("[")
        case .paneNext:            return .cmd("]")
        case .paneZoom:            return KeyBinding([.command, .shift], .return)
        // The browser's chords are Safari's, on a focused browser only. ⇧⌘W
        // closes a tab for the same Stage Manager reason as tmux's, and
        // ⇧⌘[ / ⇧⌘] step tabs because ⌃Tab never reaches the app.
        case .browserNewTab:       return .cmd("t")
        case .browserEditAddress:  return .cmd("l")
        case .browserReload:       return .cmd("r")
        case .browserBack:         return .cmd("[")
        case .browserForward:      return .cmd("]")
        case .browserCloseTab:     return .cmdShift("w")
        case .browserReopenTab:    return .cmdShift("t")
        case .browserPreviousTab:  return .cmdShift("[")
        case .browserNextTab:      return .cmdShift("]")
        case .browserSelectTab:    return KeyBinding([.command], .character("1"))
        case .browserTabOverview:  return .cmdShift("\\")
        case .browserFind:         return .cmd("f")
        case .browserShareFile:    return .cmdShift("s")
        }
    }

    /// Whether the registered `UIKeyCommand` sets
    /// `wantsPriorityOverSystemBehavior`, which promotes it above text input
    /// and focus movement for the first responder.
    ///
    /// These values reproduce the hand-written list this registry replaced,
    /// exactly. They are not a style choice — a chord that needed the flag and
    /// silently lost it becomes a shortcut that stops firing only while the
    /// terminal holds focus, which is the hardest kind of regression to notice.
    /// `ShortcutRegistryTests` pins them against the shipped behavior.
    var wantsPriorityOverSystemBehavior: Bool {
        switch self {
        case .previousSession, .nextSession, .refreshTerminal,
             .toggleAgentCenter, .toggleArtifacts, .toggleFilesPanel,
             .paneSplitSideBySide, .paneSplitStacked,
             .panePrevious, .paneNext, .paneZoom:
            return true
        // Registered on the terminal only while a Duo context pane holds the
        // browser's focus, where they must beat SwiftTerm's text input.
        case .browserNewTab, .browserEditAddress, .browserReload, .browserBack, .browserForward,
             .browserCloseTab, .browserReopenTab, .browserPreviousTab, .browserNextTab,
             .browserSelectTab, .browserTabOverview, .browserFind, .browserShareFile:
            return true
        case .newHost, .quickSwitchPalette, .openSettings, .connect,
             .findOpen, .findNext, .findPrevious,
             .tmuxNewWindow, .tmuxCloseWindow, .tmuxPreviousWindow,
             .tmuxNextWindow, .tmuxSelectWindow, .tmuxMoveWindowLeft, .tmuxMoveWindowRight:
            return false
        }
    }

    /// Actions the terminal container registers. The rest ride SwiftUI
    /// `.keyboardShortcut` on hidden buttons in `ContentView` / the host editor,
    /// and the browser's on hidden buttons in the browser (see
    /// `ArtifactsBrowserShortcuts`), which the terminal relays only while a
    /// Duo context pane holds the browser's focus.
    static var terminalActions: [ShortcutAction] {
        allCases.filter { $0 != .newHost && $0 != .connect && $0.group != .artifacts }
    }

    static var browserActions: [ShortcutAction] { actions(in: .artifacts) }

    static func actions(in group: ShortcutGroup) -> [ShortcutAction] {
        allCases.filter { $0.group == group }
    }
}
