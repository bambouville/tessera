import SwiftUI
import UIKit

struct StatusDot: View {
    var color: Color
    var pulse: Bool = false
    var size: CGFloat = 7

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // JSX uses tess-pulse keyframe (box-shadow ring); SwiftUI translates as opacity since replicating the box-shadow ring isn't worth the added complexity.
    var body: some View {
        // The pulse is a Core Animation loop on the dot's own layer, so it costs
        // the main thread nothing per frame. A SwiftUI repeatForever animation
        // updates the view graph every frame, and inside the sidebar List that
        // re-ran the whole List's update each frame while a session was live.
        // A static pulse holds the bright frame so the dot still reads as live
        // under DEBUG automation / Reduce Motion.
        if pulse && !reduceMotion && !ContinuousMotion.isSuppressed {
            PulsingDotLayer(color: UIColor(color))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
    }
}

/// Restores a Core Animation pulse after app suspension or a window change.
class OpacityPulseView: UIView {
    private let pulseKey: String
    private let pulseLayer: CALayer?
    private let opacity: (from: Double, to: Double)
    private let duration: TimeInterval
    private let timing: CAMediaTimingFunctionName?
    private var pulseEnabled = false

    init(frame: CGRect, pulseKey: String, pulseLayer: CALayer? = nil,
         opacity: (from: Double, to: Double) = (1, 0.35), duration: TimeInterval = 1.15,
         timing: CAMediaTimingFunctionName? = nil) {
        self.pulseKey = pulseKey
        self.pulseLayer = pulseLayer
        self.opacity = opacity
        self.duration = duration
        self.timing = timing
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setOpacityPulseEnabled(_ enabled: Bool) {
        pulseEnabled = enabled
        updateOpacityPulse()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let center = NotificationCenter.default
        let name = UIApplication.didBecomeActiveNotification
        center.removeObserver(self, name: name, object: nil)
        if window != nil {
            center.addObserver(self, selector: #selector(applicationDidBecomeActive(_:)), name: name, object: nil)
        }
        updateOpacityPulse()
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        updateOpacityPulse()
    }

    private func updateOpacityPulse() {
        let target = pulseLayer ?? layer
        guard pulseEnabled, window != nil else {
            target.removeAnimation(forKey: pulseKey)
            return
        }
        guard target.animation(forKey: pulseKey) == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = opacity.from
        pulse.toValue = opacity.to
        pulse.duration = duration
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = timing.map { CAMediaTimingFunction(name: $0) }
        target.add(pulse, forKey: pulseKey)
    }
}

/// A filled circle whose opacity breathes between 0.4 and 1 every 1.6 s, run by
/// the render server rather than SwiftUI.
private struct PulsingDotLayer: UIViewRepresentable {
    let color: UIColor

    func makeUIView(context: Context) -> DotView { DotView(frame: .zero) }
    func updateUIView(_ view: DotView, context: Context) {
        view.color = color
        view.setOpacityPulseEnabled(true)
    }
    static func dismantleUIView(_ view: DotView, coordinator: ()) {
        view.setOpacityPulseEnabled(false)
    }

    final class DotView: OpacityPulseView {
        private let dot: CAShapeLayer
        var color: UIColor = .clear {
            didSet { if color != oldValue { applyColor() } }
        }

        init(frame: CGRect) {
            let dot = CAShapeLayer()
            self.dot = dot
            super.init(frame: frame, pulseKey: "pulse", pulseLayer: dot,
                       opacity: (0.4, 1), duration: 1.6, timing: .easeInEaseOut)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            layer.addSublayer(dot)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.frame = bounds
            dot.path = UIBezierPath(ovalIn: bounds).cgPath
            CATransaction.commit()
            applyColor()
        }

        private func applyColor() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.fillColor = color.resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
        }
    }
}

/// A connection dot that also carries a "needs attention" state. The dot keeps
/// its connection colour — amber on the dot already means connecting — and the
/// attention state is a ring around it instead. The ring arrives with three
/// ripples, then holds still: a one-time cue, never a continuous blink.
struct AttentionStatusDot: View {
    var color: Color
    var attention: Bool
    var attentionColor: Color
    var size: CGFloat = 7

    @State private var rippleTrigger = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ringDiameter: CGFloat { size + 6 }
    private var ringWidth: CGFloat { max(1.5, size * 0.2) }
    private var ringTransition: AnyTransition {
        reduceMotion || ContinuousMotion.isSuppressed
            ? .opacity
            : .scale(scale: 0.5).combined(with: .opacity)
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            // Overlays never take layout space, so the host label beside the
            // dot does not move when the ring comes or goes.
            .overlay {
                if attention {
                    ZStack {
                        Circle()
                            .strokeBorder(attentionColor, lineWidth: ringWidth)
                        Circle()
                            .strokeBorder(attentionColor, lineWidth: ringWidth)
                            .keyframeAnimator(
                                initialValue: Ripple(),
                                trigger: rippleTrigger
                            ) { ring, ripple in
                                ring.scaleEffect(ripple.scale).opacity(ripple.opacity)
                            } keyframes: { _ in
                                KeyframeTrack(\.scale) {
                                    Self.ripple(to: 2.2)
                                    Self.ripple(to: 2.2)
                                    Self.ripple(to: 2.2)
                                }
                                KeyframeTrack(\.opacity) {
                                    Self.ripple(from: 0.85)
                                    Self.ripple(from: 0.85)
                                    Self.ripple(from: 0.85)
                                }
                            }
                    }
                    .frame(width: ringDiameter, height: ringDiameter)
                    .transition(ringTransition)
                    // The ring and its ripple overflow the dot; taps there
                    // belong to whatever control sits underneath.
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .animation(.easeOut(duration: 0.2), value: attention)
            .onChange(of: attention) { _, isOn in
                guard isOn, !reduceMotion, !ContinuousMotion.isSuppressed else { return }
                rippleTrigger += 1
            }
    }

    private struct Ripple {
        var scale: CGFloat = 1
        var opacity: Double = 0
    }

    @KeyframeTrackContentBuilder<CGFloat>
    private static func ripple(to scale: CGFloat) -> some KeyframeTrackContent<CGFloat> {
        MoveKeyframe(1)
        LinearKeyframe(scale, duration: 0.8, timingCurve: .easeOut)
    }

    @KeyframeTrackContentBuilder<Double>
    private static func ripple(from opacity: Double) -> some KeyframeTrackContent<Double> {
        MoveKeyframe(opacity)
        LinearKeyframe(0, duration: 0.8)
    }
}

private struct StatusDotPreviewPalette: View {
    var mode: AppearanceMode

    var body: some View {
        let tokens = DesignTokens.make(mode: mode, accent: .blue)

        HStack(spacing: 12) {
            StatusDot(color: tokens.green)
            StatusDot(color: tokens.green, pulse: true)
            AttentionStatusDot(color: tokens.green, attention: true, attentionColor: tokens.amber)
        }
        .padding()
        .background(tokens.bg)
        .environment(\.designTokens, tokens)
    }
}

#Preview {
    VStack(spacing: 20) {
        StatusDotPreviewPalette(mode: .dark)
        StatusDotPreviewPalette(mode: .light)
    }
    .padding()
}
