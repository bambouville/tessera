// Local chords belong to their screen, rather than the remappable app registry.
import SwiftUI
import UIKit
import Observation
import TesseraInputCore

struct ScreenShortcutContext: Equatable {
    enum Screen: String, CaseIterable {
        case agentList, agentThread, agentComposer, changeset, files, find, palette
        case terminal, artifacts, address, continuation, artifactOverview

        var title: String {
            switch self {
            case .agentList: return String(localized: "Agent Threads")
            case .agentThread: return String(localized: "Agent Thread")
            case .agentComposer: return String(localized: "Agent Composer")
            case .changeset: return String(localized: "Change-Set Review")
            case .files: return String(localized: "Files")
            case .find: return String(localized: "Find")
            case .palette: return String(localized: "Command Palette")
            case .terminal: return String(localized: "Terminal")
            case .artifacts: return String(localized: "Artifacts")
            case .address: return String(localized: "Artifact Address")
            case .continuation: return String(localized: "Session continued elsewhere")
            case .artifactOverview: return String(localized: "Tab Overview")
            }
        }
    }
    let screen: Screen
    var shortcuts: [ScreenShortcut] = []
    // Browser chords remain remappable, including deliberate unbinds.
    var registryActions: [ShortcutAction] = []

    static func standard(_ screen: Screen) -> Self {
        let shortcuts: [ScreenShortcut]
        switch screen {
        case .agentList: shortcuts = [.searchThreads, .newAgent, .previousThread, .nextThread, .openTerminal]
        case .agentThread: shortcuts = [.searchThreads, .newAgent, .openTerminal]
        case .agentComposer: shortcuts = [.searchThreads, .newAgent, .sendMessage, .interrupt]
        case .changeset: shortcuts = [.nextChange, .previousChange, .nextFile, .previousFile, .layout, .fullFile, .viewed]
        case .files: shortcuts = [.completePath, .previousItem, .nextItem, .openPath, .cancelPath]
        case .find: shortcuts = [.nextMatch, .previousMatch, .dismiss]
        case .palette, .address: shortcuts = [.previousItem, .nextItem, .openSelection, .dismiss]
        case .terminal: shortcuts = [.pageUp, .pageDown]
        case .continuation: shortcuts = [.takeBack]
        case .artifactOverview: shortcuts = [.dismiss]
        case .artifacts: shortcuts = []
        }
        return Self(screen: screen, shortcuts: shortcuts,
                    registryActions: screen == .artifacts ? ShortcutAction.browserActions : [])
    }

    var routingKeys: Set<KeyEquivalent> {
        Set(shortcuts.flatMap(\.bindings).map { ScreenShortcut.equivalent($0.key) })
    }

    /// Field handlers historically accept modified navigation keys too. Pick
    /// the most specific alias (Shift-Return before Return in find).
    func route(_ key: KeyEquivalent, modifiers: EventModifiers = []) -> ScreenShortcut? {
        var result: ScreenShortcut?
        var specificity = -1
        for shortcut in shortcuts {
            for binding in shortcut.bindings where ScreenShortcut.equivalent(binding.key) == key {
                if modifiers.contains(EventModifiers(binding.modifiers)), binding.modifiers.count > specificity {
                    result = shortcut
                    specificity = binding.modifiers.count
                }
            }
        }
        return result
    }

    static func agent(focus: AgentCenterV2PresentationModel.KeyboardFocus, detail: Bool,
                      listNavigation: Bool, promptDigits: Bool) -> Self {
        var result = standard(focus == .composer ? .agentComposer : detail ? .agentThread : .agentList)
        result.shortcuts = [.searchThreads, .newAgent]
        if listNavigation { result.shortcuts += [.previousThread, .nextThread] }
        if promptDigits { result.shortcuts.append(.answerOption) }
        if focus == .composer { result.shortcuts.append(.sendMessage) }
        if focus != .composer && focus != .promptAnswer { result.shortcuts.append(.openTerminal) }
        if detail && (focus == .composer || focus == .action) { result.shortcuts.append(.interrupt) }
        return result
    }

    static func changeset(editing: Bool, agentCenter: Bool, canSplit: Bool,
                          hasFullFile: Bool, hasComment: Bool) -> Self {
        var result = standard(.changeset)
        if editing { result.shortcuts = [] }
        if !canSplit { result.shortcuts.removeAll { $0 == .layout } }
        if !hasFullFile { result.shortcuts.removeAll { $0 == .fullFile } }
        if agentCenter && !editing { result.shortcuts.append(.comment) }
        if agentCenter && hasComment { result.shortcuts.append(.cancelComment) }
        return result
    }
}

/// Each entry owns its title and every alias. Command buttons and UIKit key
/// commands consume these bindings; field handlers use the context’s `route`.
enum ScreenShortcut: String, CaseIterable {
    case searchThreads, newAgent, previousThread, nextThread, answerOption, openTerminal, interrupt, sendMessage
    case nextChange, previousChange, nextFile, previousFile, layout, fullFile, viewed, comment, cancelComment
    case completePath, previousItem, nextItem, openPath, cancelPath, nextMatch, previousMatch, openSelection, dismiss
    case pageUp, pageDown, takeBack

    var title: String {
        switch self {
        case .searchThreads: return String(localized: "Search Agent Threads")
        case .newAgent: return String(localized: "New Agent")
        case .previousThread: return String(localized: "Previous Agent Thread")
        case .nextThread: return String(localized: "Next Agent Thread")
        case .answerOption: return String(localized: "Answer Agent Prompt Option")
        case .openTerminal: return String(localized: "Open Exact Agent Terminal")
        case .interrupt: return String(localized: "Interrupt Agent")
        case .sendMessage: return String(localized: "Send Agent Message")
        case .nextChange: return String(localized: "Next Change")
        case .previousChange: return String(localized: "Previous Change")
        case .nextFile: return String(localized: "Next File")
        case .previousFile: return String(localized: "Previous File")
        case .layout: return String(localized: "Side-by-Side")
        case .fullFile: return String(localized: "Full File")
        case .viewed: return String(localized: "Mark Viewed")
        case .comment: return String(localized: "Comment")
        case .cancelComment: return String(localized: "Cancel Comment")
        case .completePath: return String(localized: "Complete Path")
        case .previousItem: return String(localized: "Previous Item")
        case .nextItem: return String(localized: "Next Item")
        case .openPath: return String(localized: "Open Path")
        case .cancelPath: return String(localized: "Dismiss Suggestions or Cancel Path")
        case .nextMatch: return String(localized: "Next Match")
        case .previousMatch: return String(localized: "Previous Match")
        case .openSelection: return String(localized: "Open Selection")
        case .dismiss: return String(localized: "Cancel")
        case .pageUp: return String(localized: "Terminal Page Up")
        case .pageDown: return String(localized: "Terminal Page Down")
        case .takeBack: return String(localized: "Take Back Control")
        }
    }

    var bindings: [KeyBinding] {
        switch self {
        case .searchThreads: return [.cmd("f")]
        case .newAgent: return [.cmd("n")]
        case .previousThread, .previousItem: return [KeyBinding([], .up)]
        case .nextThread, .nextItem: return [KeyBinding([], .down)]
        case .answerOption: return (1...9).map { KeyBinding([], .character(String($0))) }
        case .openTerminal: return [KeyBinding([.command], .return)]
        case .interrupt, .cancelComment, .cancelPath, .dismiss: return [KeyBinding([], .escape)]
        case .sendMessage: return [KeyBinding([.command], .return), KeyBinding([.control], .return)]
        case .nextChange: return [KeyBinding([], .character("j")), KeyBinding([], .down)]
        case .previousChange: return [KeyBinding([], .character("k")), KeyBinding([], .up)]
        case .nextFile: return [KeyBinding([], .character("]"))]
        case .previousFile: return [KeyBinding([], .character("["))]
        case .layout: return [KeyBinding([], .character("u"))]
        case .fullFile: return [KeyBinding([], .character("f"))]
        case .viewed: return [KeyBinding([], .character("v"))]
        case .comment: return [KeyBinding([], .character("c"))]
        case .completePath: return [KeyBinding([], .tab)]
        case .openPath, .nextMatch, .openSelection, .takeBack: return [KeyBinding([], .return)]
        case .previousMatch: return [KeyBinding([.shift], .return)]
        case .pageUp: return [KeyBinding([], .pageUp), KeyBinding([.shift], .pageUp)]
        case .pageDown: return [KeyBinding([], .pageDown), KeyBinding([.shift], .pageDown)]
        }
    }

    func chord(_ notation: ModifierNotation) -> String {
        if self == .answerOption { return KeyChordRange(modifiers: [], from: "1", to: "9").rendered(notation, compact: true) }
        let keys = bindings.map { $0.rendered(notation) }.joined(separator: " / ")
        return self == .takeBack ? keys + " / " + String(localized: "Typing") : keys
    }

    static func equivalent(_ key: BindingKey) -> KeyEquivalent {
        switch key {
        case .up: return .upArrow
        case .down: return .downArrow
        case .escape: return .escape
        case .return: return .return
        case .tab: return .tab
        case .pageUp: return .pageUp
        case .pageDown: return .pageDown
        case .character(let value): return KeyEquivalent(value.first ?? "?")
        default: preconditionFailure("unsupported screen shortcut key")
        }
    }
}

/// Scene/window-local claims. Unchanged SwiftUI updates never reorder claims.
/// No terminal output, keyboard-event or frame observers are installed.
@MainActor @Observable
final class ScreenShortcutContexts {
    static let shared = ScreenShortcutContexts()
    private struct Claim {
        let id: UUID
        weak var anchor: UIView?
        var context: ScreenShortcutContext
        var activation: String?
        var fallback: Bool
    }
    private var claims: [Claim] = []

    func activate(_ id: UUID, anchor: UIView, context: ScreenShortcutContext, activation: String? = nil, fallback: Bool = false) {
        if let index = claims.firstIndex(where: { $0.id == id }), claims[index].anchor === anchor,
           claims[index].activation == activation, claims[index].fallback == fallback {
            // Availability changed, not focus. Do not jump ahead of a child.
            if claims[index].context != context { claims[index].context = context }
            return
        }
        claims.removeAll { $0.id == id || $0.anchor == nil }
        claims.append(Claim(id: id, anchor: anchor, context: context, activation: activation, fallback: fallback))
    }

    func remove(_ id: UUID) {
        if claims.contains(where: { $0.id == id }) { claims.removeAll { $0.id == id } }
    }

    func current(in window: UIWindow?) -> ScreenShortcutContext? {
        guard let window else { return nil }
        var front = window.rootViewController
        while let presented = front?.presentedViewController, !presented.isBeingDismissed { front = presented }
        let presentedView = front !== window.rootViewController ? front?.view : nil
        let visible = claims.filter { claim in
            guard let anchor = claim.anchor, anchor.window === window else { return false }
            if let presentedView, !anchor.isDescendant(of: presentedView) { return false }
            var view: UIView? = anchor
            while let current = view {
                if current.isHidden || current.alpha == 0 { return false }
                view = current.superview
            }
            return true
        }
        // A root scope supplies commands without owning a descendant's
        // focus. Mount/update order must not put it over a focused field or
        // review. Among focused scopes, the latest activation wins.
        return (visible.last { !$0.fallback } ?? visible.last)?.context
    }
}

private struct ScreenShortcutPublisher: UIViewRepresentable {
    let context: ScreenShortcutContext?
    let activation: String?
    let fallback: Bool
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.configure(self.context, activation: activation, fallback: fallback) }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.configure(nil) }

    final class Anchor: UIView {
        private let id = UUID()
        private var context: ScreenShortcutContext?
        private var activation: String?
        private var fallback = false
        func configure(_ context: ScreenShortcutContext?, activation: String? = nil, fallback: Bool = false) {
            self.context = context; self.activation = activation; self.fallback = fallback; publish()
        }
        override func didMoveToWindow() { super.didMoveToWindow(); publish() }
        private func publish() {
            if let context, window != nil { ScreenShortcutContexts.shared.activate(id, anchor: self, context: context, activation: activation, fallback: fallback) }
            else { ScreenShortcutContexts.shared.remove(id) }
        }
    }
}

private struct ScreenShortcutModifier: ViewModifier {
    let context: ScreenShortcutContext
    let active: Bool
    let activation: String?
    let fallback: Bool
    @State private var visible = false
    func body(content: Content) -> some View {
        content.background {
            ScreenShortcutPublisher(context: visible && active ? context : nil, activation: activation, fallback: fallback)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

extension View {
    func screenShortcutContext(_ context: ScreenShortcutContext, active: Bool = true, activation: String? = nil, fallback: Bool = false) -> some View {
        modifier(ScreenShortcutModifier(context: context, active: active, activation: activation, fallback: fallback))
    }
}
