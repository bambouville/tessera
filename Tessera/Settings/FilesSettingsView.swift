// Tessera/Settings/FilesSettingsView.swift
// Remote Files settings.

import SwiftUI

struct FilesSettingsView: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.designTokens) private var T

    private let cleanupOptions: [(value: Int, label: LocalizedStringResource)] = [
        (0, "Off"),
        (1, "1 d"),
        (7, "7 d"),
        (30, "30 d")
    ]
    private let destinationOptions: [(value: String, label: LocalizedStringResource)] = [
        ("cwd", "Session Cwd"),
        ("temp", "Temp Folder")
    ]

    var body: some View {
        @Bindable var appearance = appearance
        Form {
            Section {
                Picker("Temp File Cleanup", selection: $appearance.filesReaperDays) {
                    ForEach(cleanupOptions, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                    if !cleanupOptions.contains(where: { $0.value == appearance.filesReaperDays }) {
                        Text("\(appearance.filesReaperDays) d").tag(appearance.filesReaperDays)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("Cleanup")
            } footer: {
                Text("How many days paste/temp files survive on hosts before the reaper deletes them on connect")
            }
            Section {
                Picker("Default Upload Destination", selection: $appearance.filesDefaultDestination) {
                    ForEach(destinationOptions, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("Uploads")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Where the upload sheet starts for each host")
                    Text("Cwd-follow shell integration lives in the Files panel. When no directory signal exists, the panel shows an Install button there.")
                }
            }
        }
        .formStyle(.grouped)
        .stackBoundary()
    }
}
