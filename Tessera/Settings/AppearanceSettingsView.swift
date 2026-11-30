// Grouped Settings pages own their scrolling; the host owns navigation titles.
import SwiftUI
import UIKit

struct AppearanceSettingsView: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.colorScheme) private var systemColorScheme

    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    var body: some View {
        @Bindable var appearance = appearance
        Form {
            Section {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) { modeOptions }
                    VStack(spacing: 16) { modeOptions }
                }
            } header: {
                Text("Mode")
            } footer: {
                Text("Affects app chrome — terminal uses its own theme")
            }
            chromeSection
            TerminalFontSettingsSection()
            if isPhone {
                Section("Terminal Color Theme") {
                    Picker("Terminal Color Theme", selection: $appearance.terminalThemeSelection) {
                        Text("Automatic").tag(TerminalTheme.automaticID)
                        ForEach(TerminalTheme.all) { theme in
                            Text(verbatim: theme.name).tag(theme.id)
                        }
                    }
                    .pickerStyle(.menu)
                }
            } else {
                Section {
                    Stepper(value: $appearance.topBarHeight, in: AppearancePreferences.topBarHeightRange, step: 1) {
                        LabeledContent { Text("\(Int(appearance.topBarHeight)) pt") } label: { Text("Top Bar Height") }
                    }
                    TopBarHeightPreview(height: appearance.topBarHeight)
                } header: {
                    Text("Top Bar")
                } footer: {
                    Text("Drives both the absolute strip height and the proportional size of icons, tabs, and labels inside it")
                }
            }
        }
        .formStyle(.grouped)
        .stackBoundary()
    }

    private var chromeSection: some View {
        @Bindable var appearance = appearance
        return Section {
            Picker("Chrome Material", selection: $appearance.chromeMaterial) {
                ForEach(ChromeMaterial.supportedCases) { material in
                    Text(material.label).tag(material)
                }
            }
            .pickerStyle(.menu)
            LabeledContent {
                HStack(spacing: 4) {
                    ForEach(AccentName.allCases.filter { $0 != .custom }, id: \.rawValue) { accent in
                        accentSwatch(accent)
                    }
                    ColorPicker("Custom Accent", selection: Binding(
                        get: { Color(rgbInt: appearance.customAccentRGB) },
                        set: { color in
                            appearance.customAccentRGB = rgbInt(of: color)
                            appearance.accent = .custom
                        }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityAddTraits(appearance.accent == .custom ? .isSelected : [])
                    .simultaneousGesture(TapGesture().onEnded { appearance.accent = .custom })
                }
            } label: {
                Text("Accent Color")
            }
        } header: {
            Text("Chrome")
        } footer: {
            if isPhone {
                Text("Sidebar, toolbars and keyboard bar. Materials this iPhone can't draw are hidden.")
            } else {
                Text("Sidebar, toolbars and keyboard bar. Materials this iPad can't draw are hidden.")
            }
        }
    }

    private var modeOptions: some View {
        ForEach([AppearanceModeOption.system, .dark, .light], id: \.rawValue) { mode in
            modeCard(mode)
        }
    }

    private func modeCard(_ mode: AppearanceModeOption) -> some View {
        let light = mode == .light || (mode == .system && systemColorScheme == .light)
        let tile = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            appearance.mode = mode
        } label: {
            VStack(spacing: 10) {
                Text(verbatim: "$ whoami\nuser\n$ _")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(mode == .system ? Color.gray : (light ? Color.black : Color.white))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background {
                        if mode == .system {
                            HStack(spacing: 0) {
                                Color(white: 0.95)
                                Color(white: 0.11)
                            }
                        } else {
                            light ? Color(white: 0.95) : Color(white: 0.11)
                        }
                    }
                    .clipShape(tile)
                    // Display & Brightness outlines every preview, so a tile
                    // that matches the grouped row's own fill keeps its edge.
                    .overlay(tile.strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
                // `.primary` would resolve to the button's tint.
                Text(mode.displayName)
                    .font(.subheadline)
                    .foregroundStyle(Color.primary)
                Image(systemName: appearance.mode == mode ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(appearance.mode == mode ? Color.accentColor : Color.secondary)
            }
            .frame(minWidth: 76, maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(appearance.mode == mode ? .isSelected : [])
    }

    private func accentSwatch(_ accent: AccentName) -> some View {
        Button {
            appearance.accent = accent
        } label: {
            Circle()
                .fill(swatchColor(for: accent))
                .frame(width: 28, height: 28)
                .padding(4)
                .overlay {
                    if appearance.accent == accent {
                        Circle().stroke(swatchColor(for: accent), lineWidth: 2)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(accent.displayName))
        .accessibilityAddTraits(appearance.accent == accent ? .isSelected : [])
    }

    private func swatchColor(for accent: AccentName) -> Color {
        switch accent {
        case .blue: return Color(red: 61.0 / 255, green: 158.0 / 255, blue: 1)
        case .green: return Color(red: 74.0 / 255, green: 222.0 / 255, blue: 128.0 / 255)
        case .amber: return Color(red: 252.0 / 255, green: 211.0 / 255, blue: 77.0 / 255)
        case .custom: return Color(rgbInt: appearance.customAccentRGB)
        }
    }

    private func rgbInt(of color: Color) -> Int {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Int(round(r * 255)) << 16) | (Int(round(g * 255)) << 8) | Int(round(b * 255))
    }
}

/// Live miniature of the in-session top bar at the chosen height. Mirrors
/// the v2 layout used by `SessionTopBar` (sidebar toggle, host pill with
/// tmux tag, three tabs with the active one accent-tinted, `+`, and home)
/// and applies the same `height / defaultTopBarHeight` scale factor to
/// every interior literal so the preview tracks the live bar 1:1. Built
/// against the user's active TerminalTheme so theme switches reflow the
/// preview chrome.
private struct TopBarHeightPreview: View {
    let height: Double

    @Environment(AppearancePreferences.self) private var appearance

    private var theme: TerminalTheme {
        TerminalTheme.find(id: appearance.terminalThemeID)
    }

    private var T: DesignTokens {
        theme.chromeTokens(applying: appearance)
    }

    /// Same formula as `SessionTopBar.scale` — keeps the preview's
    /// proportions in lockstep with the live bar.
    private var scale: CGFloat {
        max(0.6, CGFloat(height) / CGFloat(AppearancePreferences.defaultTopBarHeight))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                chromeIcon("sidebar.left")

                hostPill

                tabRow

                Spacer(minLength: 4)

                plusButton

                chromeIcon("house")
            }
            .padding(.horizontal, 14)
            .frame(height: CGFloat(height))
            .frame(maxWidth: .infinity)
            .background(theme.bg)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(T.border)
                    .frame(height: 0.5)
            }

            // A sliver of "terminal canvas" so the preview reads as a
            // device frame rather than a floating bar — same bg as the
            // chrome, so the seam between them is invisible until the
            // border above kicks in.
            Text(verbatim: "(base) user@ipad ~ %")
                .font(Typography.ui(size: max(9, 11 * scale)))
                .foregroundStyle(theme.fg.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(theme.bg)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(T.border, lineWidth: 1)
        )
    }

    private func chromeIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14 * scale, weight: .medium))
            .foregroundStyle(T.fgMuted)
            .frame(width: 28 * scale, height: 24 * scale)
    }

    private var hostPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(T.green)
                .frame(width: 7 * scale, height: 7 * scale)
            Text(verbatim: "Local Mac")
                .font(Typography.ui(size: 12 * scale, weight: .medium))
                .foregroundStyle(T.fg)
            Text(verbatim: "·")
                .font(Typography.ui(size: 11 * scale))
                .foregroundStyle(T.fgDim)
            Text("tmux")
                .font(.system(size: 10 * scale, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(T.fgMuted)
        }
    }

    private var tabRow: some View {
        HStack(spacing: 2) {
            previewTab(name: "codex", number: 1, isActive: false)
            previewTab(name: "build", number: 2, isActive: true)
            previewTab(name: "zsh",   number: 3, isActive: false)
        }
    }

    /// Sample window names in the tab-bar preview — not copy.
    private func previewTab(name: String, number: Int, isActive: Bool) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: name)
                .font(Typography.ui(size: 12 * scale, weight: isActive ? .medium : .regular))
                .foregroundStyle(isActive ? T.fg : T.fgMuted)
            Text(Chord([.command], .character(Character("\(number)")))
                    .rendered(appearance.modifierNotation))
                .font(Typography.ui(size: 10.5 * scale))
                .foregroundStyle(isActive ? T.accent : T.fgFaint)
        }
        .padding(.horizontal, 9)
        .frame(height: 24 * scale)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive ? T.accentSoft : SwiftUI.Color.clear)
        )
    }

    private var plusButton: some View {
        Image(systemName: "plus")
            .font(.system(size: 10 * scale, weight: .semibold))
            .foregroundStyle(T.fgMuted)
            .frame(width: 22 * scale, height: 22 * scale)
            .background(
                Circle()
                    .strokeBorder(T.borderStrong, lineWidth: 0.5)
            )
    }
}


struct SettingsFormField<Content: View>: View {
    let label: LocalizedStringKey
    var sub: LocalizedStringKey?
    @ViewBuilder var content: () -> Content

    var body: some View {
        Section {
            content()
        } header: {
            Text(label)
        } footer: {
            if let sub { Text(sub) }
        }
    }
}

/// One switch in its own group. The row already names the setting, so the
/// group carries no header (as in iOS Settings), only the explaining footer.
struct SettingsFormToggle: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    @Binding var isOn: Bool

    var body: some View {
        Section {
            Toggle(title, isOn: $isOn)
        } footer: {
            if let subtitle { Text(subtitle) }
        }
    }
}

/// Shared by Appearance and Terminal, so both routes edit the same preferences.
struct TerminalFontSettingsSection: View {
    @Environment(AppearancePreferences.self) private var appearance

    var body: some View {
        @Bindable var appearance = appearance
        Section {
            NavigationLink {
                TerminalFontPickerPage()
            } label: {
                LabeledContent("Font") {
                    Text(verbatim: TerminalFontCatalog.all.first(where: { $0.id == appearance.terminalFontID })?.name ?? appearance.terminalFontID)
                }
            }
            .accessibilityIdentifier("terminal-font-picker")
            Stepper(value: $appearance.fontSize, in: 10...20, step: 1) {
                LabeledContent { Text("\(Int(appearance.fontSize)) pt") } label: { Text("Size") }
            }
            .accessibilityIdentifier("terminal-font-size")
            Text(verbatim: "0O1lI {}[]() -> ~$#")
                .font(TerminalFontResolver.font(id: appearance.terminalFontID, size: appearance.fontSize))
                .textSelection(.enabled)
                .accessibilityIdentifier("terminal-font-preview")
        } header: {
            Text("Terminal Font")
        } footer: {
            Text("Applies to the terminal grid only — app chrome keeps its own face")
        }
    }
}

private struct TerminalFontPickerPage: View {
    @Environment(AppearancePreferences.self) private var appearance
    @ScaledMetric(relativeTo: .body) private var fontNameSize: CGFloat = 17

    var body: some View {
        Form {
            Section("Terminal Font") {
                ForEach(TerminalFontCatalog.all) { option in
                    Button {
                        appearance.terminalFontID = option.id
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: option.name)
                                    .font(TerminalFontResolver.font(id: option.id, size: fontNameSize))
                                Text(option.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if appearance.terminalFontID == option.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                        .foregroundStyle(.primary)
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("terminal-font-option-\(option.id)")
                    .accessibilityAddTraits(appearance.terminalFontID == option.id ? .isSelected : [])
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Terminal Font")
        .stackBoundary()
    }
}
