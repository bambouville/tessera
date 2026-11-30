// Tessera/Design/Typography.swift
import SwiftUI
import CoreText
import UIKit

/// The top strip that spans the sidebar, the Agents list and the open thread
/// on a regular-width iPad. Every title on it uses one size (bold) and every
/// glyph one size and weight, so the three columns read as a single bar.
enum ChromeStrip {
    static let titleSize: CGFloat = 17
    static let glyphSize: CGFloat = 15
    static let glyphWeight: Font.Weight = .medium
    static var glyphFont: Font { .system(size: glyphSize, weight: glyphWeight) }
    static let buttonSize: CGFloat = 44

    @MainActor
    static var isIPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && !ProcessInfo.processInfo.isiOSAppOnMac
    }

    private static var standardInset: CGFloat {
        if #available(iOS 26, *) { 10 } else { 3 }
    }

    /// The shared one-line title reserves the space above the centerline in
    /// each column. Longer headings and status text can extend below it.
    struct Centerline: View {
        var panelTopInset: CGFloat = 0

        var body: some View {
            ZStack {
                Color.clear.frame(width: 0, height: ChromeStrip.buttonSize)
                Text(verbatim: "M").tesseraSansScaled(size: ChromeStrip.titleSize, weight: .bold).hidden()
            }
            .fixedSize()
            .frame(width: 0)
            .padding(.vertical, ChromeStrip.standardInset - panelTopInset)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

extension VerticalAlignment {
    /// The top strip's centerline. A stacked title marks it on its first line,
    /// so controls beside it center there, level with the other columns'
    /// controls, rather than on the two-line block.
    private enum ChromeStripLine: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let chromeStripLine = VerticalAlignment(ChromeStripLine.self)
}

extension View {
    func chromeStripTitle() -> some View {
        modifier(ChromeStripTitle())
    }
}

private struct ChromeStripTitle: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        ChromeStripFirstLineLayout {
            content.lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "M").fixedSize().hidden().accessibilityHidden(true)
        }
        .tesseraSansScaled(size: ChromeStrip.titleSize, weight: .bold)
    }
}

/// Use a one-line reference in the same font to locate the visible title's
/// first line, even when the visible title wraps over several lines.
private struct ChromeStripFirstLineLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        subviews[1].place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .chromeStripLine else { return nil }
        let title = subviews[0].dimensions(in: ProposedViewSize(bounds.size))
        let line = subviews[1].dimensions(in: .unspecified)
        return title[.firstTextBaseline] - line[.firstTextBaseline] + line.height / 2
    }
}

enum Typography {
    /// System interface text that follows the nearest Apple text style.
    static func ui(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let font = Font.system(textStyle(for: size))
        return weight == .regular ? font : font.weight(weight)
    }

    /// Pure size-to-style mapping shared by interface text and boundary tests.
    static func textStyle(for size: CGFloat) -> Font.TextStyle {
        switch size {
        case ...11.5: .caption2
        case ...12.5: .caption
        case ...13.5: .footnote
        case ...15.5: .subheadline
        case ...16.5: .callout
        case ...18.5: .body
        case ...21: .title3
        case ...25: .title2
        case ...31: .title
        default: .largeTitle
        }
    }

    /// Non-scaling interface text for chrome sized from a fixed bar height.
    static func uiFixed(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font.system(size: size, weight: weight)
    }

    /// Terminal text, code, paths, commands and addresses; scales with Dynamic Type.
    static func code(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font.custom("JetBrainsMono-Regular", size: size, relativeTo: .body)
            .weight(weight)
    }

    /// Non-scaling code for fixed chrome and terminal-grid screenshot harnesses.
    static func codeFixed(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font.custom("JetBrainsMono-Regular", fixedSize: size)
            .weight(weight)
    }

    /// Preserves a resolved UI string while styling its literal code tokens.
    static func uiText(_ text: String, size: CGFloat, codeTokens: [String]) -> Text {
        var attributed = AttributedString(text)
        for token in codeTokens where !token.isEmpty {
            if let range = attributed.range(of: token, options: .backwards) {
                attributed[range].font = code(size: size)
            }
        }
        return Text(attributed)
    }

    static func tesseraSans(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font.system(size: size, weight: weight, design: .default)
    }
}

// MARK: - Semantic text roles
//
// Route same-role text through these instead of picking sizes at call sites —
// the audit that introduced them found seven page-title specs and five kicker
// specs in the wild. Callers retain their own case for titles and section labels.
extension Typography {
    /// Oversized landing header — the Hosts page and host detail only.
    static var heroTitle: Font { .largeTitle.weight(.bold) }
    /// Top-level page/pane title (sessions, keys, known hosts, agents,
    /// settings, tunnels) and full-screen flow step titles (Nearby Setup),
    /// phone and iPad.
    static var pageTitle: Font { .title.weight(.bold) }
    /// Sheet and modal title.
    static var sheetTitle: Font { .headline }
    /// Section label in the caller's case. Pair with `.tracking(0.6)` and
    /// `T.fgDim` at the call site.
    static var kicker: Font { .footnote.weight(.semibold) }
}

// MARK: - Dynamic Type support for sans

extension UIContentSizeCategory {
    /// UIKit counterpart of a SwiftUI `DynamicTypeSize`, so `UIFontMetrics`
    /// resolves against the SwiftUI environment — including any
    /// `.dynamicTypeSize(...)` caps upstream — rather than the app-global
    /// setting.
    init(_ size: DynamicTypeSize) {
        switch size {
        case .xSmall:         self = .extraSmall
        case .small:          self = .small
        case .medium:         self = .medium
        case .large:          self = .large
        case .xLarge:         self = .extraLarge
        case .xxLarge:        self = .extraExtraLarge
        case .xxxLarge:       self = .extraExtraExtraLarge
        case .accessibility1: self = .accessibilityMedium
        case .accessibility2: self = .accessibilityLarge
        case .accessibility3: self = .accessibilityExtraLarge
        case .accessibility4: self = .accessibilityExtraExtraLarge
        case .accessibility5: self = .accessibilityExtraExtraExtraLarge
        @unknown default:     self = .large
        }
    }
}

/// `code` scales with Dynamic Type (`relativeTo: .body`) but
/// `tesseraSans` cannot — SwiftUI's `Font.system(size:)` is fixed-size and has
/// no `relativeTo` variant. This modifier closes the gap: it recomputes the
/// point size through `UIFontMetrics`, resolved from the SwiftUI
/// `dynamicTypeSize` environment so `.dynamicTypeSize(...)` caps apply to
/// sans exactly as they do to mono.
private struct ScaledTesseraSans: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let size: CGFloat
    let weight: Font.Weight
    let textStyle: UIFont.TextStyle

    func body(content: Content) -> some View {
        let traits = UITraitCollection(
            preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize)
        )
        return content.font(.system(
            size: UIFontMetrics(forTextStyle: textStyle)
                .scaledValue(for: size, compatibleWith: traits),
            weight: weight
        ))
    }
}

extension View {
    /// Caps Dynamic Type growth for text inside fixed-height chrome bars
    /// (session top bar, find bar), whose heights are user settings that feed
    /// terminal layout and cannot grow. Apply to button LABELS or plain text,
    /// never to a view carrying a `.sheet`/`.popover`: presented content
    /// inherits the environment of the view its presentation modifier is
    /// attached to, and modal content must keep unrestricted text scaling.
    func chromeBarTextCap() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

extension View {
    /// `Typography.tesseraSans` that tracks Dynamic Type like `code`
    /// does. Use for sans copy that sits next to scaling mono content, so
    /// values and their explanations grow together.
    func tesseraSansScaled(
        size: CGFloat,
        weight: Font.Weight = .regular,
        relativeTo style: UIFont.TextStyle = .body
    ) -> some View {
        modifier(ScaledTesseraSans(size: size, weight: weight, textStyle: style))
    }
}

/// Call once at app startup (e.g. from TesseraApp.init) to register any
/// embedded TTF fonts in the main bundle before SwiftUI tries to resolve them.
func registerEmbeddedFonts() {
    guard let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) else { return }
    CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
}
