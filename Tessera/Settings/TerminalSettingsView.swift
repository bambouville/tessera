// Tessera/Settings/TerminalSettingsView.swift
// Native terminal controls keep the existing AppearancePreferences bindings.
import SwiftUI
import UIKit
import UserNotifications

struct TerminalSettingsView: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(BellController.self) private var bellController
    @Environment(\.designTokens) private var T

    @State private var showDenialSheet = false

    private var isPhone: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    var body: some View {
        @Bindable var appearance = appearance

        Form {
            TerminalFontSettingsSection()
            Section {
                cursorPreview
                Picker("Cursor Style", selection: $appearance.cursorStyle) {
                    ForEach(CursorStyleOption.allCases, id: \.rawValue) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.menu)
                Toggle("Cursor Blink", isOn: $appearance.cursorBlink)
            } header: {
                Text("Cursor")
            } footer: {
                Text("Blink the terminal cursor")
            }
            Section {
                Stepper(value: $appearance.scrollbackLines, in: 1000...50000, step: 1000) {
                    LabeledContent("Scrollback Lines", value: "\(appearance.scrollbackLines)")
                }
                Toggle("Smooth Scrolling", isOn: $appearance.smoothScrollingEnabled)
                if appearance.smoothScrollingEnabled {
                    LabeledContent("Glide Speed") {
                        Slider(value: $appearance.smoothScrollingSpeed,
                               in: AppearancePreferences.smoothScrollingSpeedRange) {
                            Text("Glide Speed")
                        } minimumValueLabel: {
                            Text("Slow")
                        } maximumValueLabel: {
                            Text("Fast")
                        }
                    }
                }
            } header: {
                Text("Scrollback")
            } footer: {
                Text("Glide with momentum after trackpad flicks · scrollback only, apps like vim stay untouched")
            }
            SettingsFormToggle(
                title: "Program Status",
                subtitle: "Show needs input, finished and failed on tabs and session lists when programs report it (OSC 7501) · works without Agent Center",
                isOn: $appearance.programStatusEnabled
            )
            Section {
                if isPhone {
                    Toggle("Restore on Launch", isOn: Binding(
                        get: { appearance.sessionRestorePolicy != .never },
                        set: { appearance.sessionRestorePolicy = $0 ? .always : .never }
                    ))
                } else {
                    Picker("Previous Connections", selection: $appearance.sessionRestorePolicy) {
                        ForEach(SessionRestorePolicy.allCases, id: \.rawValue) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    .pickerStyle(.menu)
                }
            } header: {
                Text("Startup")
            } footer: {
                Text(startupPolicyDescription)
            }
            Section {
                Toggle("Sound", isOn: $appearance.bellSoundEnabled)
                Toggle("Visual Flash", isOn: $appearance.bellVisualEnabled)
                Toggle("Notify When Backgrounded", isOn: $appearance.bellNotificationEnabled)
                    .onChange(of: appearance.bellNotificationEnabled) { _, newValue in
                        guard newValue else { return }
                        Task {
                            if await bellController.requestPermission().deniedBeforeAsking { showDenialSheet = true }
                        }
                    }
                Button("Test Bell", action: testBell)
            } header: {
                Text("Bell")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Soft tink when the terminal emits BEL · mixes with music")
                    Text("Accent glow + dot on the tmux tab pill that bell'd")
                    Text("Banner when any program emits terminal BEL while Tessera isn't focused")
                }
            }
        }
        .formStyle(.grouped)
        .stackBoundary()
        .sheet(isPresented: $showDenialSheet) {
            NotificationPermissionDenialSheet(
                detail: String(localized: "Tessera can't send terminal-bell banners while iOS notifications are off. Turn notifications on in Settings, then come back.")
            )
        }
        .task {
            // First-visit nudge: if the user hasn't been asked yet
            // and the toggle is on (default), trigger the iOS prompt
            // so the away-channel actually works without them having
            // to flip the switch off-and-on. No-op once the system
            // status is determined either way.
            guard appearance.bellNotificationEnabled else { return }
            _ = await bellController.requestPermissionIfNeeded()
        }
    }

    /// Fire a synthetic bell so users can audit their channel choices.
    /// `isOriginOnScreen: false` ensures sound + notification routes
    /// fire even though we're technically in the foreground; the bell
    /// is "from the test button," not "from the pane the user is
    /// staring at."
    private func testBell() {
        bellController.ring(
            source: .session(UUID()),
            isOriginOnScreen: false,
            hostDisplayName: "tessera",
            paneTitle: "test"
        )
    }

    private var startupPolicyDescription: LocalizedStringKey {
        switch appearance.sessionRestorePolicy {
        case .ask:
            return "Ask before reopening saved-host sessions on fresh launch"
        case .always:
            return "Reopen restorable saved-host sessions without prompting"
        case .never:
            return "Do not remember previous saved-host sessions"
        }
    }

    /// Live cursor preview. Mirrors the actual terminal canvas, which is
    /// pinned to black regardless of app theme — so the preview color choices
    /// are also fixed (white text on black bg) instead of following T tokens.
    private var cursorPreview: some View {
        HStack(alignment: .center, spacing: 0) {
            Text(verbatim: "$ echo hello")
                .font(Typography.code(size: appearance.fontSize))
                .foregroundStyle(.white.opacity(0.85))

            BlinkingCursor(
                style: appearance.cursorStyle,
                blink: appearance.cursorBlink,
                fontSize: appearance.fontSize
            )
            .padding(.leading, 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(T.border, lineWidth: 1)
        )
    }


}

/// Renders one of three cursor shapes inside a fixed mono-cell-sized box,
/// optionally toggling visibility on a 1Hz cycle. `TimelineView(.periodic)`
/// re-renders the body twice per second so blinking happens for free without
/// state plumbing.
private struct BlinkingCursor: View {
    let style: CursorStyleOption
    let blink: Bool
    let fontSize: Double

    var body: some View {
        let cellWidth = CGFloat(fontSize) * 0.6
        let cellHeight = CGFloat(fontSize) * 1.2
        let strokeThickness = max(1.5, CGFloat(fontSize) * 0.1)
        let cursorColor = Color.white.opacity(0.9)

        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let on = !blink
                || (Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0)

            ZStack(alignment: alignment(for: style)) {
                Color.clear
                    .frame(width: cellWidth, height: cellHeight)

                shape(width: cellWidth, height: cellHeight, stroke: strokeThickness)
                    .foregroundStyle(cursorColor)
                    .opacity(on ? 1 : 0)
            }
        }
    }

    private func alignment(for style: CursorStyleOption) -> Alignment {
        switch style {
        case .block:     return .center
        case .bar:       return .leading
        case .underline: return .bottom
        }
    }

    @ViewBuilder
    private func shape(width: CGFloat, height: CGFloat, stroke: CGFloat) -> some View {
        switch style {
        case .block:
            Rectangle().frame(width: width, height: height)
        case .bar:
            Rectangle().frame(width: stroke, height: height)
        case .underline:
            Rectangle().frame(width: width, height: stroke)
        }
    }
}

/// Shown when the user enables "notify when backgrounded" but iOS
/// returns `.denied` — either because they tapped Don't Allow on the
/// permission prompt or because notifications are off in Settings.app.
/// Sends them straight to Settings.app for tessera so they can flip
/// it back on without hunting through the menu tree.
struct NotificationPermissionDenialSheet: View {
    let detail: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            Text(verbatim: detail)
                .font(.body).frame(maxWidth: .infinity, alignment: .leading).padding(24)
        }
        .modifier(NativeSheetActions(title: Text("Notifications Denied"), cancelIsClose: true, onCancel: { dismiss() }) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                    UIApplication.shared.open(url)
                }
                dismiss()
            }
            .modifier(NativeButtonStyle(prominent: true))
            .accessibilityIdentifier("notification-denied-open-settings")
        })
        .presentationDetents([.large])
        .stackBoundary()
    }
}
