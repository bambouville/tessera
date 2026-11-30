// Tessera/Settings/ChordRecorder.swift
// Capturing a chord from a live key press, and explaining what happened when
// the press never arrives.
//
// The recorder cannot be built on `UIKeyCommand`: those only fire for chords
// registered in advance, and the whole point here is to observe arbitrary
// presses. It therefore runs on its own first-responder view and reads
// `pressesBegan` directly — gate 4 in docs/keyboard-interception-research.md.
//
// A consequence worth stating: record-time and fire-time use different UIKit
// mechanisms (pressesBegan vs UIKeyCommand). That gap is exactly where the ⌥
// character-remapping trap lives, which is why the capture reports both
// `characters` and `charactersIgnoringModifiers` and validation compares them.
import SwiftUI
import UIKit
import GameController

// MARK: - Hardware keyboard presence

/// Thin wrapper so views can ask without importing GameController.
enum GCKeyboardShim {
    static var isConnected: Bool { GCKeyboard.coalesced != nil }
}

// MARK: - Capture view

/// What a single recording attempt produced.
enum ChordCapture: Equatable {
    /// A key arrived with its modifiers.
    case captured(KeyBinding, produced: String)
    /// Modifiers were held and released without any key arriving. Cannot be
    /// distinguished from "the user tapped ⌘ and let go", so this is a
    /// diagnostic hint rather than a verdict — but it is the only signal the
    /// app gets when iPadOS or the focus engine swallows a chord, and saying
    /// nothing leaves the recorder looking hung.
    case nothingArrived(heldModifiers: Set<KeyToken>)
}

final class ChordCaptureUIView: UIView {
    var onCapture: ((ChordCapture) -> Void)?
    /// Live modifier state, so the well can show ⌘ filling in as it's held.
    var onModifiersChanged: ((Set<KeyToken>) -> Void)?

    private var heldModifiers: Set<KeyToken> = []
    private var modifiersDownAt: Date?
    private var capturedThisPress = false
    private var suppressesCheatSheet = false

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, !suppressesCheatSheet {
            suppressesCheatSheet = true
            ShortcutCheatSheetController.shared.beginSuppression()
        } else if window == nil {
            endCheatSheetSuppression()
        }
    }

    fileprivate func endCheatSheetSuppression() {
        guard suppressesCheatSheet else { return }
        suppressesCheatSheet = false
        ShortcutCheatSheetController.shared.endSuppression()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key else { continue }

            if let modifier = Self.modifierToken(for: key.keyCode) {
                heldModifiers.insert(modifier)
                if modifiersDownAt == nil { modifiersDownAt = Date() }
                onModifiersChanged?(heldModifiers)
                continue
            }

            guard let binding = KeyBinding.from(key: key) else { continue }
            capturedThisPress = true
            onCapture?(.captured(binding, produced: key.characters))
        }
        // Never call super: while recording, the keyboard belongs to us and
        // nothing should reach the app's own shortcuts.
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key,
                  let modifier = Self.modifierToken(for: key.keyCode) else { continue }
            heldModifiers.remove(modifier)
            onModifiersChanged?(heldModifiers)
        }

        if heldModifiers.isEmpty {
            let held = modifiersDownAt
            modifiersDownAt = nil
            // A deliberate chord attempt holds the modifier for a moment. A
            // stray brush of ⌘ doesn't, and shouldn't produce an explanation.
            if !capturedThisPress,
               let held, Date().timeIntervalSince(held) > 0.25 {
                onCapture?(.nothingArrived(heldModifiers: []))
            }
            capturedThisPress = false
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        heldModifiers.removeAll()
        modifiersDownAt = nil
        capturedThisPress = false
        onModifiersChanged?(heldModifiers)
    }

    private static func modifierToken(for keyCode: UIKeyboardHIDUsage) -> KeyToken? {
        switch keyCode {
        case .keyboardLeftGUI, .keyboardRightGUI:         return .command
        case .keyboardLeftShift, .keyboardRightShift:     return .shift
        case .keyboardLeftControl, .keyboardRightControl: return .control
        case .keyboardLeftAlt, .keyboardRightAlt:         return .option
        default: return nil
        }
    }
}

struct ChordCaptureRepresentable: UIViewRepresentable {
    var onCapture: (ChordCapture) -> Void
    var onModifiersChanged: (Set<KeyToken>) -> Void

    func makeUIView(context: Context) -> ChordCaptureUIView {
        let view = ChordCaptureUIView()
        view.onCapture = onCapture
        view.onModifiersChanged = onModifiersChanged
        DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ uiView: ChordCaptureUIView, context: Context) {
        uiView.onCapture = onCapture
        uiView.onModifiersChanged = onModifiersChanged
        if !uiView.isFirstResponder {
            DispatchQueue.main.async { _ = uiView.becomeFirstResponder() }
        }
    }

    static func dismantleUIView(_ uiView: ChordCaptureUIView, coordinator: ()) {
        uiView.endCheatSheetSuppression()
    }
}

// MARK: - Recorder sheet

struct ChordRecorderSheet: View {
    let target: ShortcutsEditorView.RecordTarget
    let onSave: (KeyBinding?) -> Void

    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss
    @Environment(ShortcutStore.self) private var store
    @Environment(AppearancePreferences.self) private var appearance

    @State private var state: RecorderState = .listening
    @State private var liveModifiers: Set<KeyToken> = []

    private enum RecorderState: Equatable {
        case listening
        case ok(KeyBinding)
        case conflict(KeyBinding, ShortcutAction)
        case rejected(KeyBinding?, BindingRejection)
        case nothingArrived
    }

    var body: some View {
        Form {
            Section("Record Shortcut") {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: targetName)
                        .font(.body)
                        .foregroundStyle(T.fgDim)
                }

                well
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 150)

                if case .conflict = state {
                    Button("Record Again", action: reset)
                } else if state != .listening, case .ok = state {
                    EmptyView()
                } else if state != .listening {
                    Button("Record Again", action: reset)
                }
            }
        }
        .formStyle(.grouped)
        .background(
            ChordCaptureRepresentable(
                onCapture: handle,
                onModifiersChanged: { liveModifiers = $0 }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
        )
        .modifier(NativeSheetActions(title: Text("Record Shortcut"), onCancel: { dismiss() }) {
            if case .ok(let binding) = state {
                Button("Save") { onSave(binding); dismiss() }
                    .modifier(NativeButtonStyle(prominent: true))
            } else if case .conflict(let binding, _) = state {
                Button("Take It", role: .destructive) { onSave(binding); dismiss() }
                    .modifier(NativeButtonStyle(prominent: true))
            }
        })
        .presentationDetents(UIDevice.current.userInterfaceIdiom == .phone ? [.large] : [.height(360), .large])
        .stackBoundary()
    }

    private var targetName: String {
        switch target {
        case .action(let action): return action.title
        case .custom(let id):
            return store.customShortcuts.first(where: { $0.id == id })?.name ?? "custom shortcut"
        }
    }

    @ViewBuilder
    private var well: some View {
        VStack(spacing: 10) {
            switch state {
            case .listening:
                HStack(spacing: 6) {
                    if liveModifiers.isEmpty {
                        bigCap("⌘", ghost: true)
                        bigCap("?", ghost: true)
                    } else {
                        ForEach(Chord(liveModifiers).tokens, id: \.self) { token in
                            bigCap(token.rendered(appearance.modifierNotation))
                        }
                        bigCap("?", ghost: true)
                    }
                }
                message("Press the keys you want.\nthey won't reach the terminal while recording.")

            case .ok(let binding):
                bigChord(binding, tint: T.green)
                message("**Free.** Nothing else in Tessera uses it, and iPadOS lets it through.")

            case .conflict(let binding, let owner):
                bigChord(binding, tint: T.amber)
                message("**Already used by \"\(owner.title)\".**\nsaving takes it — \(owner.title) becomes unbound until you give it another.")

            case .rejected(let binding, let reason):
                if let binding { bigChord(binding, tint: T.red) }
                message("**\(reason.headline).**\n\(reason.detail)")

            case .nothingArrived:
                bigCap("⌘", ghost: true)
                message("**Nothing arrived.**\nif you pressed a key with that modifier, iPadOS or the focus engine is keeping it — try a letter or punctuation key with ⌘.")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(wellFill)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    wellStroke,
                    style: StrokeStyle(lineWidth: 1, dash: state == .listening ? [4, 3] : [])
                )
        )
    }

    private var wellFill: Color {
        switch state {
        case .listening:      return T.accentSoft
        case .ok:             return T.green.opacity(0.08)
        case .conflict:       return T.amber.opacity(0.08)
        case .rejected, .nothingArrived: return T.red.opacity(0.07)
        }
    }

    private var wellStroke: Color {
        switch state {
        case .listening:      return T.accent
        case .ok:             return T.green.opacity(0.5)
        case .conflict:       return T.amber.opacity(0.5)
        case .rejected, .nothingArrived: return T.red.opacity(0.5)
        }
    }

    private func bigChord(_ binding: KeyBinding, tint: Color) -> some View {
        HStack(spacing: 4) {
            ForEach(binding.renderedParts(appearance.modifierNotation), id: \.self) { part in
                bigCap(part, tint: tint)
            }
        }
    }

    private func bigCap(_ text: String, ghost: Bool = false, tint: Color? = nil) -> some View {
        Text(verbatim: text)
            .font(Typography.ui(size: 15, weight: .medium))
            .foregroundStyle(ghost ? T.fgFaint : (tint ?? T.fg))
            .frame(minWidth: 38, minHeight: 38)
            .padding(.horizontal, 6)
            .background(ghost ? Color.clear : T.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(
                        ghost ? T.borderStrong : (tint ?? T.borderStrong),
                        style: StrokeStyle(lineWidth: 1, dash: ghost ? [3, 2] : [])
                    )
            )
    }

    /// `LocalizedStringKey` keeps the `**bold**` rendering the old
    /// `.init(markdown)` gave, and puts every literal in the catalog.
    private func message(_ markdown: LocalizedStringKey) -> some View {
        Text(markdown)
            .font(Typography.ui(size: 11))
            .foregroundStyle(T.fgMuted)
            .multilineTextAlignment(.center)
            .lineSpacing(3)
            .frame(maxWidth: 300)
    }

    private func reset() {
        state = .listening
        liveModifiers = []
    }

    private func handle(_ capture: ChordCapture) {
        switch capture {
        case .nothingArrived:
            // Only meaningful while still waiting — not after a verdict.
            if state == .listening { state = .nothingArrived }

        case .captured(let binding, let produced):
            // The action being rebound must not conflict with itself, and
            // chords only conflict where both can be live: the browser's ⌘T
            // and tmux's ⌘T never are (`ShortcutSurface`). Custom shortcuts
            // live on the terminal.
            var existing = store.allBindings
            let surface: ShortcutSurface
            if case .action(let action) = target {
                existing.removeValue(forKey: action)
                surface = action.surface
            } else {
                surface = .terminal
            }
            existing = existing.filter { $0.key.surface.overlaps(surface) }

            // The browser's chords ride SwiftUI's keyboard shortcuts, which
            // have no function, Delete, Home, End or page keys.
            if surface == .browser, binding.keyEquivalent == nil {
                state = .rejected(binding, .notCapturable(String(
                    localized: "The artifacts browser can't take this key. Try a letter or a punctuation key."
                )))
                return
            }

            switch binding.validate(producedCharacters: produced, existing: existing) {
            case .ok:
                // A custom shortcut can also collide with another custom one;
                // the built-in table above doesn't cover that.
                if let clash = store.customShortcut(matching: binding),
                   case .custom(let editingID) = target, clash.id != editingID {
                    state = .rejected(binding, .reservedBySystem(String(
                        localized: "\"\(clash.name)\" already uses this chord.",
                        comment: "Chord conflict; the argument is another custom shortcut's name"
                    )))
                } else if let clash = store.customShortcut(matching: binding),
                          case .action = target, surface.overlaps(.terminal) {
                    state = .rejected(binding, .reservedBySystem(String(
                        localized: "\"\(clash.name)\" already uses this chord.",
                        comment: "Chord conflict; the argument is another custom shortcut's name"
                    )))
                } else {
                    state = .ok(binding)
                }
            case .conflict(let owner):
                state = .conflict(binding, owner)
            case .rejected(let reason):
                state = .rejected(binding, reason)
            }
        }
    }
}
