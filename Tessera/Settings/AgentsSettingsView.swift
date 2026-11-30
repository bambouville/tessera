// Tessera/Settings/AgentsSettingsView.swift
import SwiftUI

struct AgentsSettingsView: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(BellController.self) private var bellController
    @Environment(\.designTokens) private var T

    @State private var showNotificationDenialSheet = false

    var body: some View {
        @Bindable var appearance = appearance

        Form {

            SettingsFormToggle(
                title: "Agent Center",
                subtitle: "Discover Claude and Codex sessions · precise status requires an optional host hook · disabling does not uninstall host hooks",
                isOn: $appearance.agentCenterEnabled
            )
            .onChange(of: appearance.agentCenterEnabled) { _, enabled in
                guard enabled, appearance.agentCenterNotificationsEnabled else { return }
                requestAgentNotificationPermission()
            }

            SettingsFormToggle(
                title: "Agent Attention Notifications",
                subtitle: "iOS notification when an off-screen agent finishes, fails or needs input while Tessera is running in the background · never terminal or transcript content · iPadOS may suspend longer sessions",
                isOn: $appearance.agentCenterNotificationsEnabled
            )
            .disabled(!appearance.agentCenterEnabled)
            .onChange(of: appearance.agentCenterNotificationsEnabled) { _, enabled in
                if enabled {
                    requestAgentNotificationPermission()
                }
            }

            Section {
                Toggle("Needs Input", isOn: $appearance.agentCenterNotifyInputEnabled)
                    .accessibilityIdentifier("agent-notify-input")
                Toggle("Finished", isOn: $appearance.agentCenterNotifyFinishedEnabled)
                    .accessibilityIdentifier("agent-notify-finished")
                Toggle("Failed", isOn: $appearance.agentCenterNotifyFailedEnabled)
                    .accessibilityIdentifier("agent-notify-failed")
                Toggle("Show Details", isOn: $appearance.agentCenterNotifyDetailsEnabled)
                    .accessibilityIdentifier("agent-notify-details")
            } header: {
                Text("Notifications")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("A question or a permission request")
                    Text("A turn completed")
                    Text("A turn ended with an error")
                    Text("Agent, session name and host · off shows only what happened")
                    Text(verbatim: agentNotificationCoordinationText)
                }
            }
            .disabled(!appearance.agentCenterEnabled || !appearance.agentCenterNotificationsEnabled)

            // §agent scroll lock — opt into the working-agent scroll freeze
            // per provider. Detection, cards, and attention notifications are
            // untouched; only the frozen viewport goes away.

            Section {
                Toggle("Claude Code", isOn: $appearance.agentScrollLockClaudeCodeEnabled)
                Toggle("Codex", isOn: $appearance.agentScrollLockCodexEnabled)
            } header: {
                Text("Agent Scroll Lock")
            } footer: {
                Text("Hold the terminal still while an agent is working, so streaming output stays put. Requires Agent Center.")
            }
            .disabled(!appearance.agentCenterEnabled)
        }
        .formStyle(.grouped)
        .stackBoundary()
        .sheet(isPresented: $showNotificationDenialSheet) {
            NotificationPermissionDenialSheet(
                detail: String(localized: "Tessera can't notify you when an off-screen agent finishes, fails or needs input while the app is backgrounded. Turn notifications on in Settings, then come back.")
            )
        }
        .task {
            guard appearance.agentCenterEnabled,
                  appearance.agentCenterNotificationsEnabled else { return }
            if await bellController.requestPermission().deniedBeforeAsking { showNotificationDenialSheet = true }
        }
    }

    private var agentNotificationCoordinationText: String {
        if appearance.bellNotificationEnabled {
            return String(localized: "Terminal-bell background notifications are also enabled by your override. They can duplicate alerts and are less precise because any program can ring BEL. Without a notification server, completions after iPadOS suspends Tessera are recovered when you return.")
        }
        return String(localized: "Enabling precise agent alerts automatically turns off terminal-bell background notifications once. You can override that later under Terminal. Without a notification server, completions after iPadOS suspends Tessera are recovered when you return.")
    }

    private func requestAgentNotificationPermission() {
        Task {
            if await bellController.requestPermission().deniedBeforeAsking { showNotificationDenialSheet = true }
        }
    }
}
