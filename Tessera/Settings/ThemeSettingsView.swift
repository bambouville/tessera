// Tessera/Settings/ThemeSettingsView.swift
// Native theme choices and a terminal-text preview share the persisted selection.
import SwiftUI

struct ThemeSettingsView: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance

    var body: some View {
        Form {
            Section {
                themeChoice("Automatic", id: TerminalTheme.automaticID)
                ForEach(TerminalTheme.all) { theme in
                    themeChoice(Text(verbatim: theme.name), id: theme.id)
                }
            } header: {
                Text("Themes")
            } footer: {
                Text("Follows light and dark mode")
            }
            Section("Preview") { preview(of: selectedTheme) }
            backgroundSection
        }
        .formStyle(.grouped)
        .stackBoundary()
    }

    private func themeChoice(_ title: LocalizedStringKey, id: String) -> some View {
        themeChoice(Text(title), id: id)
    }

    private func themeChoice(_ title: Text, id: String) -> some View {
        Button {
            appearance.terminalThemeSelection = id
        } label: {
            HStack {
                title.foregroundStyle(.primary)
                Spacer()
                if appearance.terminalThemeSelection == id {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .frame(minHeight: 44)
        }
        .accessibilityAddTraits(appearance.terminalThemeSelection == id ? .isSelected : [])
    }

    // MARK: - Background picture

    private var selectedTheme: TerminalTheme {
        TerminalTheme.find(id: appearance.terminalThemeID)
    }

    private var backgroundSection: some View {
        @Bindable var appearance = appearance
        return Section("Background") {
            Picker("Background", selection: $appearance.terminalBackgroundUsesImage) {
                Text("Theme Color").tag(false)
                Text("Custom Image").tag(true)
            }
            .pickerStyle(.menu)

            if appearance.terminalBackgroundUsesImage {
                TerminalBackgroundImageControls(
                    imageID: appearance.terminalBackgroundImageID,
                    dim: appearance.terminalBackgroundDim,
                    blur: appearance.terminalBackgroundBlur,
                    fillMode: TerminalBackgroundFillMode(
                        rawValue: appearance.terminalBackgroundFillMode
                    ) ?? .fill,
                    theme: selectedTheme,
                    onImport: { data in
                        guard let imported = TerminalBackgroundImageStore.importImage(data: data) else {
                            NSLog("[TerminalBackground] global import failed")
                            return
                        }
                        if let old = appearance.terminalBackgroundImageID {
                            TerminalBackgroundImageStore.delete(id: old)
                        }
                        appearance.terminalBackgroundImageID = imported.id
                    },
                    onRemove: {
                        if let old = appearance.terminalBackgroundImageID {
                            TerminalBackgroundImageStore.delete(id: old)
                        }
                        appearance.terminalBackgroundImageID = nil
                        appearance.terminalBackgroundUsesImage = false
                    },
                    onDimChanged: { appearance.terminalBackgroundDim = $0 },
                    onBlurChanged: { appearance.terminalBackgroundBlur = $0 },
                    onFillModeChanged: { appearance.terminalBackgroundFillMode = $0.rawValue },
                    usesFormRows: true
                )

                if appearance.terminalBackgroundImageID != nil {
                    Text("Applies to every session unless a host overrides it. Full-screen apps that set their own colors (vim, htop) paint over the picture.")
                        .font(.footnote)
                        .foregroundStyle(T.fgDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Solid color from the selected theme.")
                    .font(.footnote)
                    .foregroundStyle(T.fgDim)
            }
        }
    }

    private func preview(of theme: TerminalTheme) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "$ ls -la")
                .foregroundStyle(theme.fg)
            Text(verbatim: "drwxr-xr-x  projects/")
                .foregroundStyle(theme.accent)
            Text(verbatim: "-rw-r--r--  readme.md")
                .foregroundStyle(theme.fg.opacity(0.6))
        }
        .font(Typography.code(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .background(theme.bg)
    }
}
