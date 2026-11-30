import SwiftUI
import UIKit

/// Kept in window coordinates: pane clipping and the 28pt chrome cannot crop it.
/// The hosting view never participates in hit testing or terminal input.
private struct PaneThreadHoverAnchor: UIViewRepresentable {
    let text: String?
    let hovering: Bool
    let tokens: DesignTokens
    let colorScheme: ColorScheme
    let material: ChromeMaterial
    let reduceTransparency: Bool

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {
        view.update(text: text, hovering: hovering, tokens: tokens, colorScheme: colorScheme,
                    material: material, reduceTransparency: reduceTransparency)
    }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.stop() }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        private var text: String?
        private var hovering = false
        private var colorScheme: ColorScheme?
        private var tokens: DesignTokens?
        private var material: ChromeMaterial?
        private var reduceTransparency: Bool?
        private var pending: Task<Void, Never>?
        private var host: UIHostingController<AnyView>?
        private weak var observedWindow: UIWindow?
        private var scroll: UIPanGestureRecognizer?
        private var tap: UITapGestureRecognizer?

        init() { super.init(frame: .zero); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(text: String?, hovering: Bool, tokens: DesignTokens, colorScheme: ColorScheme,
                    material: ChromeMaterial, reduceTransparency: Bool) {
            guard self.text != text || self.hovering != hovering || self.colorScheme != colorScheme
                || self.tokens != tokens || self.material != material
                || self.reduceTransparency != reduceTransparency else { return }
            hide()
            self.text = text; self.hovering = hovering; self.colorScheme = colorScheme
            self.tokens = tokens; self.material = material; self.reduceTransparency = reduceTransparency
            guard hovering, let text else { return }
            if let window { observeInput(in: window) }
            pending = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard let self, !Task.isCancelled, self.hovering, self.text == text,
                      let window = self.window else { return }
                // The tooltip is hosted outside the view's environment, and
                // Reduce Transparency is read-only there: resolve it here.
                let effective = reduceTransparency ? ChromeMaterial.solid : material
                // Sized like Android's 12 sp tooltip: a tip, not body text (callout read too large).
                let content = AnyView(Text(verbatim: text).font(.caption).foregroundStyle(tokens.fg)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 9).padding(.vertical, 6)
                    .floatingGlass(effective, tint: tokens.sidebarBg, solidFill: tokens.chromeSolidBg,
                                   in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .chromeBorder(effective, color: tokens.border,
                                  in: RoundedRectangle(cornerRadius: 8, style: .continuous)))
                let host = UIHostingController(rootView: content)
                host.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
                host.view.backgroundColor = .clear
                host.view.isUserInteractionEnabled = false
                host.view.accessibilityIdentifier = "pane-thread-hover-help"
                let width = min(340, window.bounds.width - 24)
                let size = host.sizeThatFits(in: CGSize(width: width, height: window.bounds.height / 2))
                let anchor = self.convert(self.bounds, to: window)
                let x = min(max(12, anchor.midX - size.width / 2), window.bounds.width - size.width - 12)
                let keyboardTop = window.keyboardLayoutGuide.layoutFrame.minY
                let bottom = keyboardTop > window.safeAreaInsets.top
                    ? min(window.bounds.maxY - 12, keyboardTop - 8) : window.bounds.maxY - 12
                let top = window.safeAreaInsets.top + 28
                let y = min(max(top, anchor.maxY + 4), max(top, bottom - size.height))
                host.view.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
                window.addSubview(host.view)
                self.host = host
            }
        }

        private func observeInput(in window: UIWindow) {
            observedWindow = window
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
            scroll.allowedScrollTypesMask = .all
            scroll.allowedTouchTypes = [] // indirect wheel/trackpad scrolling only
            scroll.cancelsTouchesInView = false
            scroll.delaysTouchesBegan = false
            scroll.delaysTouchesEnded = false
            scroll.delegate = self
            window.addGestureRecognizer(scroll); self.scroll = scroll
            let tap = UITapGestureRecognizer()
            tap.cancelsTouchesInView = false
            tap.delegate = self
            window.addGestureRecognizer(tap); self.tap = tap
        }
        @objc private func scrolled() { hide() }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Observe touch-down without recognizing or competing with the terminal.
            if gestureRecognizer === tap { hide(); return false }
            return true
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
        private func hide() {
            pending?.cancel(); pending = nil
            host?.view.removeFromSuperview(); host = nil
            if let scroll { observedWindow?.removeGestureRecognizer(scroll) }
            if let tap { observedWindow?.removeGestureRecognizer(tap) }
            scroll = nil; tap = nil; observedWindow = nil
        }
        func stop() { hide(); hovering = false }
        override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { stop() } }
    }
}

private struct PaneThreadHoverHelp: ViewModifier {
    let provider: String
    let state: String?
    let counts: String
    let focused: Bool
    @Environment(ShortcutStore.self) private var store: ShortcutStore?
    // Optional like the store: a glyph hosted outside the root environment
    // (a separately hosted pane header) must not trap; it reads the default.
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hovering = false

    func body(content: Content) -> some View {
        let chord = StoredShortcut.binding(.toggleAgentCenter, in: store)?.rendered(appearance?.modifierNotation ?? .glyph)
        let text = PaneThreadTooltipText.build(provider: provider, stateWords: state.map(PaneThreadGlyph.words),
            countSummary: counts, chord: chord, focused: focused)
        content
            .onHover { hovering = $0 }
            .background(PaneThreadHoverAnchor(text: text, hovering: hovering, tokens: T,
                colorScheme: colorScheme, material: appearance?.chromeMaterial ?? .highestSupported,
                reduceTransparency: reduceTransparency).allowsHitTesting(false))
            .help(Text(verbatim: text ?? ""))
    }
}

extension View {
    func paneThreadHoverHelp(provider: String, state: String?, counts: String = "", focused: Bool) -> some View {
        modifier(PaneThreadHoverHelp(provider: provider, state: state, counts: counts, focused: focused))
    }
}
