// Tessera/Settings/SecuritySettingsView.swift
import SwiftUI

struct SecuritySettingsView: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance

    private let autoLockOptions: [Int] = [0, 1, 5, 15, 60]

    /// Built from the number rather than stored as fixed English strings —
    /// the minute count needs each language's own plural agreement, and the
    /// fallback for a value outside the list needs the same treatment.
    private func autoLockLabel(minutes: Int) -> String {
        switch minutes {
        case 0:  return String(localized: "Never", comment: "Auto-lock delay: never lock")
        case 1:  return String(localized: "1 Minute", comment: "Auto-lock delay")
        case 60: return String(localized: "1 Hour", comment: "Auto-lock delay")
        default: return String(localized: "\(minutes) minutes", comment: "Auto-lock delay: two or more minutes")
        }
    }

    private var backgroundLockBinding: Binding<Bool> {
        Binding(
            get: { appearance.effectiveLockWhenBackgrounded },
            set: { appearance.setBackgroundLockEnabled($0) }
        )
    }

    /// Shows the effective policy: app lock forces the cover on, so the row
    /// reads on and is disabled until owner authentication is turned off.
    private var hideContentInAppSwitcherBinding: Binding<Bool> {
        Binding(
            get: { appearance.effectiveHideContentInAppSwitcher },
            set: { appearance.hideContentInAppSwitcher = $0 }
        )
    }

    var body: some View {
        @Bindable var appearance = appearance

        Form {

            SettingsFormToggle(
                title: "Require Device Owner Authentication to Unlock",
                subtitle: "Face ID first, with device-passcode fallback",
                isOn: $appearance.requireFaceIDToUnlock
            )

            Section("Auto-Lock") {
                Picker("Auto-Lock After Idle", selection: $appearance.autoLockMinutes) {
                    ForEach(autoLockOptions, id: \.self) { minutes in
                        Text(verbatim: autoLockLabel(minutes: minutes)).tag(minutes)
                    }
                    if !autoLockOptions.contains(appearance.autoLockMinutes) {
                        Text(verbatim: autoLockLabel(minutes: appearance.autoLockMinutes)).tag(appearance.autoLockMinutes)
                    }
                }
                .pickerStyle(.menu)
            }

            SettingsFormToggle(
                title: "Lock When Backgrounded",
                subtitle: "Also enables device owner authentication",
                isOn: backgroundLockBinding
            )

            SettingsFormToggle(
                title: "Hide Content in App Switcher",
                subtitle: appearance.requireFaceIDToUnlock
                    ? "Always on while device owner authentication is required"
                    : "Show a blank screen in the app switcher instead of Tessera's content",
                isOn: hideContentInAppSwitcherBinding
            )
            .disabled(appearance.requireFaceIDToUnlock)

            SettingsFormToggle(
                title: "Authorize Key Connection Bursts",
                subtitle: "Face ID or passcode; a grant may cover the same endpoint and key for 30 seconds",
                isOn: $appearance.requireBiometricForKeyUse
            )
        }
        .formStyle(.grouped)
        .stackBoundary()
    }
}
