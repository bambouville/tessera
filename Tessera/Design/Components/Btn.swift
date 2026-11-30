import SwiftUI

enum BtnStyle {
    case primary, `default`, danger
}

struct Btn<Label: View>: View {
    var action: () -> Void
    var style: BtnStyle = .default
    var compact: Bool = false
    var full: Bool = false
    var role: ButtonRole?
    @ViewBuilder var label: () -> Label

    init(
        style: BtnStyle = .default,
        compact: Bool = false,
        full: Bool = false,
        role: ButtonRole? = nil,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.action = action
        self.style = style
        self.compact = compact
        self.full = full
        self.role = role ?? (style == .danger ? .destructive : nil)
        self.label = label
    }

    /// Titles are `LocalizedStringKey`, not `String`, so every literal call
    /// site is picked up by string extraction and translated automatically.
    /// A runtime string (a host name, a user-chosen label) is not a
    /// translatable key — pass it through the `ViewBuilder` initializer above
    /// as `Text(verbatim:)` instead.
    init(
        _ titleKey: LocalizedStringKey,
        style: BtnStyle = .default,
        compact: Bool = false,
        full: Bool = false,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) where Label == Text {
        self.action = action
        self.style = style
        self.compact = compact
        self.full = full
        self.role = role ?? (style == .danger ? .destructive : nil)
        self.label = { Text(titleKey) }
    }

    var body: some View {
        Button(role: role, action: action) {
            label()
                .frame(maxWidth: full ? .infinity : nil)
        }
        .modifier(NativeButtonStyle(prominent: style == .primary))
        .controlSize(compact ? .small : .large)
        .buttonBorderShape(.capsule)
        .frame(minWidth: compact ? nil : 44, minHeight: compact ? nil : 44)
        .modifier(DestructiveButtonTint(destructive: role == .destructive))
    }
}

/// One material-aware style for app buttons and sheet confirmation actions.
/// Keep the availability branch here so iOS 18 always uses system bordered styles.
struct NativeButtonStyle: ViewModifier {
    var prominent = false
    @Environment(\.designTokens) private var T

    @ViewBuilder
    func body(content: Content) -> some View {
        let button = content.buttonBorderShape(.capsule)
        if #available(iOS 26, *), T.controlMaterial == .liquidGlass {
            if prominent { button.buttonStyle(.glassProminent) }
            else { button.buttonStyle(.glass) }
        } else {
            if prominent { button.buttonStyle(.borderedProminent) }
            else { button.buttonStyle(.bordered) }
        }
    }
}

private struct BtnPreviewPalette: View {
    var mode: AppearanceMode

    var body: some View {
        let tokens = DesignTokens.make(mode: mode, accent: .blue)

        VStack(alignment: .leading, spacing: 12) {
            // Style names, and preview-only — they must not reach the catalog.
            HStack(spacing: 8) {
                Btn(style: .primary, action: {}) { Text(verbatim: "Primary") }
                Btn(style: .default, action: {}) { Text(verbatim: "Default") }
                Btn(style: .danger, action: {}) { Text(verbatim: "Danger") }
            }

            HStack(spacing: 8) {
                Btn(style: .primary, compact: true, action: {}) { Text(verbatim: "Primary") }
                Btn(style: .default, compact: true, action: {}) { Text(verbatim: "Default") }
                Btn(style: .danger, compact: true, action: {}) { Text(verbatim: "Danger") }
            }
        }
        .padding()
        .background(tokens.bg)
        .environment(\.designTokens, tokens)
    }
}

#Preview {
    VStack(spacing: 20) {
        BtnPreviewPalette(mode: .dark)
        BtnPreviewPalette(mode: .light)
    }
    .padding()
}

private struct DestructiveButtonTint: ViewModifier {
    var destructive: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if destructive { content.tint(.red) } else { content }
    }
}
