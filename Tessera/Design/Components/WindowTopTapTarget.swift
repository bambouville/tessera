import SwiftUI
import UIKit

extension View {
    /// Also takes this control's taps through a clear UIKit control.
    ///
    /// iOS 27 gives a window that holds a scroll-to-top scroll view a top tap
    /// region (`-[UIWindow _addWindowTopTapRegion]`): a touch that starts
    /// within 16 pt of the window's top edge fails every other gesture,
    /// SwiftUI buttons included, unless it lands on a UIControl. A bar laid
    /// out flush with that edge, as Duo's pane headers are once the status bar
    /// hides, would otherwise lose the upper half of its taps. VoiceOver and
    /// keyboard activation still reach the SwiftUI control underneath.
    func windowTopTapTarget(isActive: Bool = true, _ action: @escaping () -> Void) -> some View {
        modifier(WindowTopTapTarget(isActive: isActive, action: action))
    }
}

private struct WindowTopTapTarget: ViewModifier {
    let isActive: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.overlay {
            if isActive && isEnabled {
                WindowTopTapSurface(action: action)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct WindowTopTapSurface: UIViewRepresentable {
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> UIControl {
        let control = UIControl()
        control.backgroundColor = .clear
        control.isAccessibilityElement = false
        // A recognizer rather than the control's own tracking: SwiftUI's
        // recognizers on the hosting view cancel a control's touch-up, while
        // one on the control is exempt from the region just the same.
        control.addGestureRecognizer(UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.tapped)
        ))
        return control
    }

    func updateUIView(_ control: UIControl, context: Context) {
        context.coordinator.action = action
    }

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func tapped() {
            action()
        }
    }
}

@MainActor
enum HiddenStatusBarScrollToTopPolicy {
    // iPad chrome can occupy the hidden status-bar tap region, including Duo
    // and compact windows. iPhone keeps its visible status bar's scroll-to-top.
    static func apply(to view: UIView, idiom: UIUserInterfaceIdiom? = nil) {
        guard (idiom ?? UIDevice.current.userInterfaceIdiom) == .pad else { return }
        var pending = [view]
        while let current = pending.popLast() {
            if let scroll = current as? UIScrollView, scroll.scrollsToTop { scroll.scrollsToTop = false }
            pending.append(contentsOf: current.subviews)
        }
    }

    /// The scroller alone: what a marker rechecks on layout.
    static func applyToScroller(_ scroll: UIScrollView, idiom: UIUserInterfaceIdiom? = nil) {
        guard (idiom ?? UIDevice.current.userInterfaceIdiom) == .pad, scroll.scrollsToTop else { return }
        scroll.scrollsToTop = false
    }
}

extension View {
    /// Attach inside scroll content (on each realized row for a List).
    @MainActor
    func preventHiddenStatusBarScrollToTop(isEnabled: Bool = true, idiom: UIUserInterfaceIdiom? = nil) -> some View {
        modifier(HiddenStatusBarScrollToTopModifier(isEnabled: isEnabled, idiom: idiom))
    }
}

private struct HiddenStatusBarScrollToTopModifier: ViewModifier {
    let isEnabled: Bool
    let idiom: UIUserInterfaceIdiom?
    func body(content: Content) -> some View {
        content.background(alignment: .topLeading) {
            if isEnabled && (idiom ?? UIDevice.current.userInterfaceIdiom) == .pad {
                HiddenStatusBarScrollToTopProbe(idiom: .pad)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct HiddenStatusBarScrollToTopProbe: UIViewRepresentable {
    let idiom: UIUserInterfaceIdiom
    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.idiom = idiom
        return view
    }
    func updateUIView(_ view: MarkerView, context: Context) {
        view.idiom = idiom
        view.configure()
    }

    final class MarkerView: UIView {
        var idiom: UIUserInterfaceIdiom = .unspecified
        /// The scroller whose subtree this marker last walked. Layout and
        /// SwiftUI updates run often (every row of a List has a marker), so
        /// they only recheck the nearest scroller; the subtree walk repeats
        /// when the marker lands in a different one.
        private weak var walked: UIScrollView?
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToSuperview() { super.didMoveToSuperview(); configure() }
        override func didMoveToWindow() { super.didMoveToWindow(); configure() }
        override func layoutSubviews() { super.layoutSubviews(); configure() }

        func configure() {
            guard window != nil else { return }
            var ancestor = superview
            while let current = ancestor {
                if let scroll = current as? UIScrollView {
                    guard walked !== scroll else {
                        HiddenStatusBarScrollToTopPolicy.applyToScroller(scroll, idiom: idiom)
                        return
                    }
                    walked = scroll
                    // Includes reachable nested scrollers, such as a multiline
                    // field, without changing another pane's scroll views.
                    HiddenStatusBarScrollToTopPolicy.apply(to: scroll, idiom: idiom)
                    return
                }
                ancestor = current.superview
            }
        }
    }
}
