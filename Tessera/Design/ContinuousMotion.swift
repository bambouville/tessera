import Foundation
import UIKit

/// Process-wide switch for the app's continuous (`repeatForever`) animations:
/// status-dot pulses, the launch overlay's breathing halo and blinking mark,
/// the sidebar attention pulse, the continuation "breathing" badge, and the
/// swipe pad's rings.
///
/// XCUITest waits for the target app to become idle before every public-API
/// interaction. A forever animation never lets that happen, so each tap or
/// launch sits out the full 60-second "App animations complete notification
/// not received" timeout. Reduce Motion is the user-facing off switch for
/// most of these; DEBUG automation opts in per launch with
/// `launchEnvironment["TESSERA_STATIC_RINGS"] = "1"` instead of mutating the
/// simulator's accessibility settings. Every gated element stays visible —
/// it just holds its resting frame.
enum ContinuousMotion {
    #if DEBUG
    static let isSuppressed =
        ProcessInfo.processInfo.environment["TESSERA_STATIC_RINGS"] == "1"
    #else
    static let isSuppressed = false
    #endif
}

#if DEBUG
/// DEBUG launch switch `TESSERA_SIDEBAR_RENDER_LOG=1`: the sidebar and its rows log which
/// of their properties changed each time a body runs (SwiftUI's `_logChanges`, category
/// "Changed Body Properties"). It finds what keeps re-running the sidebar List's update
/// during a cold fixture launch.
enum SidebarRenderLog {
    static let enabled = ProcessInfo.processInfo.environment["TESSERA_SIDEBAR_RENDER_LOG"] == "1"
}
#endif

#if DEBUG
/// DEBUG launch switch `TESSERA_ANIMATION_CENSUS=1`: every 10 s, log each layer in every
/// window that still carries an animation, with its owning view, key, duration and repeat
/// count. XCUITest waits for "animations complete" before each step; an iPhone HTML
/// review probe sometimes waits 60 s per step while the app is CPU-idle, so some
/// animation never completes. This names it.
enum AnimationCensus {
    static func startIfRequested() {
        guard ProcessInfo.processInfo.environment["TESSERA_ANIMATION_CENSUS"] == "1" else { return }
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in MainActor.assumeIsolated { log() } }
    }
    @MainActor static func log() {
        var found: [String] = []
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { walk(window.layer, window: String(describing: type(of: window)), into: &found) }
        }
        let responder = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).lazy.compactMap { Self.firstResponder(in: $0) }.first
        NSLog("animation-census count=%ld responder=%@ %@", found.count, responder.map { String(describing: type(of: $0)) } ?? "none",
              found.prefix(16).joined(separator: " | "))
    }
    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews { if let found = firstResponder(in: subview) { return found } }
        return nil
    }
    private static func walk(_ layer: CALayer, window: String, into found: inout [String]) {
        if let keys = layer.animationKeys(), !keys.isEmpty {
            let owner = (layer.delegate as? UIView).map { String(describing: type(of: $0)) } ?? String(describing: type(of: layer))
            let detail = keys.map { key -> String in
                guard let animation = layer.animation(forKey: key) else { return key }
                return "\(key):\(String(format: "%.2f", animation.duration))x\(animation.repeatCount)" + (layer.isHidden ? " hidden" : "")
            }
            var entry = "\(window) \(owner) [\(detail.joined(separator: ","))]"
            // A forever animation (gate38: a caret blink held XCUITest's idle wait for 60 s
            // per step): whose view is it, and is it shown?
            if let view = layer.delegate as? UIView,
               keys.contains(where: { (layer.animation(forKey: $0)?.repeatCount ?? 0) > 1_000_000 }) {
                var chain: [String] = [], ancestor = view.superview, shown = !view.isHidden && view.alpha > 0.01
                while let next = ancestor {
                    if next.isHidden || next.alpha <= 0.01 { shown = false }
                    if chain.count < 8 { chain.append(String(describing: type(of: next))) }
                    ancestor = next.superview
                }
                let visible = shown && view.window != nil
                entry += " visible=\(visible) frame=\(view.convert(view.bounds, to: nil).integral) chain=\(chain.joined(separator: "<"))"
            }
            found.append(entry)
        }
        for sublayer in layer.sublayers ?? [] { walk(sublayer, window: window, into: &found) }
    }
}
#endif
