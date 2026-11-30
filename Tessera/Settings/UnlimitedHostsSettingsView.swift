// Tessera/Settings/UnlimitedHostsSettingsView.swift
import SwiftData
import SwiftUI

/// Settings → unlimited hosts. The one place purchase, status, retry, and
/// restore UI always lives, reachable without first hitting the free limit.
/// Purchase surfaces reuse the sheet's shared components from
/// UnlimitedHostsSheet.swift.
struct UnlimitedHostsSettingsView: View {
    @Environment(\.designTokens) private var T
    @Environment(HostAccessStore.self) private var store
    @Query(sort: \PersistedHost.name) private var hosts: [PersistedHost]

    init() {}

    var body: some View {
        Form {
            Section("Your Access") {
                planTitleRow
                if let copy = planCopy { Text(copy).foregroundStyle(.secondary) }
            }
            Section("Unlimited Hosts") {
                featureRow("Features on Every Allowed Host", value: "Included")
                featureRow("iPhone + iPad", value: "Included")
                featureRow("Subscription or Tessera Account", value: "Never")
            }
            Section {
                switch store.accessState {
                case .checking: recoveryBlock
                case .free: purchaseBlock
                case .unlimited(let source): Text(statusCopy(for: source))
                }
            }
        }
        .formStyle(.grouped)
        .stackBoundary()
        .onAppear {
            // store.start() runs app-side; this only recovers a page opened
            // while the product is in the unavailable state.
            if store.isProductUnavailable {
                Task { await store.retryLoad() }
            }
        }
    }

    // MARK: - Plan card


    private var planTitleRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                planTitleText
                Spacer(minLength: 8)
                planStatusText
            }

            VStack(alignment: .leading, spacing: 4) {
                planTitleText
                planStatusText
            }
        }
    }

    private var planTitleText: some View {
        Text(planTitle)
            .font(.body)
            .foregroundStyle(T.fg)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var planStatusText: some View {
        if let status = planStatus {
            Text(status)
                .font(.body)
                .foregroundStyle(T.accent)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var planTitle: LocalizedStringResource {
        switch store.accessState {
        case .checking:
            return "Checking…"
        case .free:
            return "Free · 1 Saved Host"
        case .unlimited:
            return "Unlimited Hosts"
        }
    }

    private var planStatus: LocalizedStringResource? {
        switch store.accessState {
        case .checking:
            return nil
        case .free:
            return "\(hosts.count) of 1 saved"
        case .unlimited(let source):
            switch source {
            case .legacyPaid: return "Included"
            case .purchasedIAP: return "Active"
            }
        }
    }

    /// Plain muted copy shown under the title for the free and checking
    /// states. Legacy/purchased copy lives in the accent status box instead.
    private var planCopy: LocalizedStringResource? {
        switch store.accessState {
        case .checking:
            return "Checking the App Store for product and purchase status…"
        case .free:
            return "SSH, Mosh, tmux, files, forwarding, and every other Tessera feature are included. The one-time purchase changes only how many hosts Tessera remembers."
        case .unlimited:
            return nil
        }
    }

    private func statusCopy(for source: HostUnlimitedSource) -> LocalizedStringResource {
        switch source {
        case .legacyPaid:
            return "Unlimited hosts are included with your original paid Tessera purchase. Thank you for supporting the app early."
        case .purchasedIAP:
            return "Unlimited saved hosts are active on this Apple Account and available on your iPhone and iPad."
        }
    }


    private func featureRow(_ title: LocalizedStringKey, value: LocalizedStringKey) -> some View {
        LabeledContent { Text(value) } label: { Text(title) }
    }


    // MARK: - Purchase block (free state only)

    private var recoveryBlock: some View {
        Group {
            if let noteKind = UnlimitedHostsStateNote.kind(for: store) {
                UnlimitedHostsStateNote(
                    kind: noteKind,
                    onRetry: retryStoreLoad
                )
            }

            UnlimitedHostsRestoreLink()
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var purchaseBlock: some View {
        Group {
            if let noteKind = UnlimitedHostsStateNote.kind(for: store) {
                UnlimitedHostsStateNote(
                    kind: noteKind,
                    onRetry: noteKind == .error ? retryStoreLoad : nil
                )
            }

            UnlimitedHostsPurchaseButton()

            UnlimitedHostsRestoreLink()
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func retryStoreLoad() {
        Task { await store.retryLoad() }
    }
}
