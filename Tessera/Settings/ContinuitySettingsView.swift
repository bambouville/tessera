import SwiftUI
import TesseraCore
import UIKit

struct ContinuitySettingsView: View {
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(BootstrapCoordinator.self) private var bootstrapCoordinator
    @Environment(ActivityBroadcaster.self) private var activityBroadcaster
    @Environment(CrossDevicePairingCoordinator.self) private var crossDevicePairingCoordinator

    var body: some View {
        @Bindable var appearance = appearance
        Form {
            Section {
                Toggle("Hand Off Sessions", isOn: $appearance.handoffSessionsEnabled)
                LabeledContent { Text("Suppressed") } label: { Text("While Locked") }
            } header: {
                Text("Continuity")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Focused session appears in the App Switcher or Dock on your other devices")
                    Text("Broadcast stops; incoming continuations wait for Face ID")
                    Text("Requires the same Apple Account on both devices, Bluetooth and Wi-Fi, and Handoff enabled in System Settings. Carries a pointer to the session — never a password or private key.")
                }
            }
            Section {
                Button("Send Setup to Nearby Device") {
                    bootstrapCoordinator.startOffering(displayName: UIDevice.current.name)
                }
                .accessibilityIdentifier("continuity.nearby.send")
                Button("Receive Setup from Nearby Device") {
                    bootstrapCoordinator.startRecipientDiscovery(displayName: UIDevice.current.name)
                }
                .accessibilityIdentifier("continuity.nearby.receive")
            } header: {
                Text("Nearby Setup")
            } footer: {
                Text("Choose send on the device that already has your setup, and receive on the device inheriting it. Both are visible only while the setup screen is open. The devices compare a fresh six-digit code before Face ID can approve an encrypted transfer.")
            }
            Section {
                if let descriptor = activityBroadcaster.currentDescriptor {
                    Button("Continue Focused Session with QR") {
                        crossDevicePairingCoordinator.beginOrigin(purpose: .continueSession, descriptor: descriptor.core)
                    }
                    Button("Send Setup and Continue Focused Session") {
                        crossDevicePairingCoordinator.beginOrigin(purpose: .setUpAndContinue, descriptor: descriptor.core)
                    }
                }
                Button("Send Setup with QR") {
                    crossDevicePairingCoordinator.beginOrigin(purpose: .bootstrap)
                }
                Button("Scan Pairing Code") { crossDevicePairingCoordinator.beginScanning() }
            } header: {
                Text("Pair with Android or Another Apple Account")
            } footer: {
                Text("QR pairing works only while this foreground screen remains open. It uses local Wi-Fi addresses, compares a six-digit code, and never transfers passwords or private keys.")
            }
        }
        .formStyle(.grouped)
        .stackBoundary()
    }
}
