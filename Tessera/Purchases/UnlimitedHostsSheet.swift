// Tessera/Purchases/UnlimitedHostsSheet.swift
import SwiftUI
import UIKit

// Purchase UI for the "Unlimited Saved Hosts" non-consumable, laid out like
// Apple's own purchase sheets. All three surfaces read HostAccessStore
// from the environment; presentation, dismissal-after-purchase, and
// hasSeenUnlimitedHostsOffer bookkeeping are owned by the presenting
// coordinator, not these views.

// MARK: - Shared components (also used by UnlimitedHostsSettingsView)

/// The purchase sheet's hero: one large monochrome SF Symbol with no tile,
/// as Apple's own feature and purchase sheets do. `infinity` matches the
/// Unlimited Hosts row in Settings.
struct UnlimitedHostsSymbol: View {
    @Environment(\.designTokens) private var T

    var body: some View {
        Image(systemName: "infinity")
            .font(.system(size: 44, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(T.fg)
            .accessibilityHidden(true)
    }
}

/// Scrolling body plus purchase footer for the purchase sheets. The footer
/// is pinned under the body only on a portrait phone, where the sheet is
/// tall enough for both. A landscape phone is too short (a pinned footer
/// would hide the body), accessibility text sizes overflow either way, and on
/// an iPad form sheet a pinned footer leaves a dead gap above the button, so
/// there the footer scrolls directly after the body.
private struct PurchaseSheetScaffold<Content: View, Footer: View>: View {
    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    private var pinsFooter: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
            && verticalSizeClass != .compact
            && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        if pinsFooter {
            ScrollView { content }
                .scrollIndicators(.visible)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(T.border)
                            .frame(height: 0.5)
                        footer
                    }
                    .background(T.presentationBg)
                }
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    content
                    footer
                }
            }
            .scrollIndicators(.visible)
        }
    }
}

/// Tinted status note driven by HostAccessStore state: muted while the product
/// loads, amber while a purchase awaits approval, red on error. The error note
/// is itself the retry target only when the product failed to LOAD — after a
/// failed purchase/restore attempt (product still loaded) the purchase button
/// becomes the retry ("try again · price") and this note stays
/// informational so the two controls never race different operations.
struct UnlimitedHostsStateNote: View {
    enum Kind {
        case loading, pending, error
    }

    let kind: Kind
    var onRetry: (() -> Void)?

    @Environment(HostAccessStore.self) private var store
    @Environment(\.designTokens) private var T

    /// Maps the store onto the at-most-one visible note. Pending wins over
    /// error, which wins over loading, so the most actionable state shows.
    @MainActor
    static func kind(for store: HostAccessStore) -> Kind? {
        if store.purchasePending { return .pending }
        if store.isProductUnavailable || store.lastErrorMessage != nil { return .error }
        if store.product == nil { return .loading }
        return nil
    }

    private var text: LocalizedStringResource {
        switch kind {
        case .loading:
            return "Checking the App Store for the localized product and price…"
        case .pending:
            return "Waiting for approval. You can close this and keep using Tessera."
        case .error:
            return "The App Store could not complete the request. Your saved host is unchanged."
        }
    }

    private var color: Color {
        switch kind {
        case .loading: return T.fgMuted
        case .pending: return T.amber
        case .error: return T.red
        }
    }

    private var fill: Color {
        switch kind {
        case .loading: return T.inputBg
        case .pending: return T.amber.opacity(0.12)
        case .error: return T.red.opacity(0.10)
        }
    }

    var body: some View {
        // Load failure (no product): the note is the retry, wired to
        // retryLoad(). Purchase/restore failure (product loaded): the note is
        // non-interactive — the purchase button carries "try again · price".
        if kind == .error,
           let onRetry,
           store.product == nil || store.accessState == .checking {
            Button(action: onRetry) {
                noteContent(showRetry: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(text))
            .accessibilityHint("Double-tap to try again")
        } else {
            noteContent(showRetry: false)
        }
    }

    private func noteContent(showRetry: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(text)
                .font(Typography.ui(size: 11))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if showRetry {
                Text("Try Again")
                    .font(Typography.ui(size: 11, weight: .semibold))
                    .foregroundStyle(T.accent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(fill)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .contentShape(RoundedRectangle(cornerRadius: 7))
    }
}

/// Primary purchase button. Never renders a hard-coded price: the label takes
/// StoreKit's localized `displayPrice` and degrades to a price-less label while
/// the product is missing (which also disables the button). After a failed
/// purchase/restore attempt the button itself becomes the retry — "try again ·
/// price" — because tapping it re-runs purchase() and the store
/// clears the error at the start of the new attempt.
struct UnlimitedHostsPurchaseButton: View {
    @Environment(HostAccessStore.self) private var store
    @Environment(\.designTokens) private var T

    private var label: String {
        if store.accessState == .checking {
            return String(localized: "Checking purchase status")
        }
        if let product = store.product {
            if store.lastErrorMessage != nil {
                return String(localized: "Try Again · \(product.displayPrice)")
            }
            return String(localized: "Unlock Unlimited Hosts · \(product.displayPrice)")
        }
        return String(localized: "Unlock Unlimited Hosts")
    }

    private var isDisabled: Bool {
        store.accessState != .free
            || store.purchaseInFlight
            || store.purchasePending
            || store.product == nil
    }

    var body: some View {
        Btn(style: .primary, full: true, action: { Task { await store.purchase() } }) {
            HStack(spacing: 8) {
                if store.purchaseInFlight {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                Text(verbatim: label)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // 24pt label + Btn's 2×10pt vertical padding = 44pt minimum target.
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .accessibilityLabel(Text(verbatim: label))
    }
}

/// Accent link that runs an explicit restore (the only path allowed to call
/// AppStore.sync(), since it can prompt for App Store authentication).
struct UnlimitedHostsRestoreLink: View {
    @Environment(HostAccessStore.self) private var store
    @Environment(\.designTokens) private var T

    var body: some View {
        Button {
            Task { await store.restore() }
        } label: {
            Text("Restore Purchases")
                .font(Typography.ui(size: 12))
                .foregroundStyle(T.accent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.purchaseInFlight)
        .opacity(store.purchaseInFlight ? 0.45 : 1)
    }
}

// MARK: - Full explainer / purchase sheet

/// The one full purchase sheet. Shown at most once automatically (first
/// over-limit save attempt) and thereafter only on explicit request from the
/// limit notice or Settings. "not now" only dismisses; the parent observes the
/// store for the post-purchase transition and owns `hasSeenUnlimitedHostsOffer`.
struct UnlimitedHostsSheet: View {
    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss
    @Environment(HostAccessStore.self) private var store

    init() {}

    var body: some View {
        PurchaseSheetScaffold {
            explainerContent
        } footer: {
            purchaseFooter
        }
        .background(T.presentationBg)
        .modifier(NativeSheetChrome(title: Text("Unlimited Saved Hosts"), onClose: { dismiss() }))
        .stackBoundary()
        // iPad sizes the sheet as a form; a phone sheet is always large.
        .presentationSizing(.form)
        .presentationDetents([.large])
        .presentationContentInteraction(.scrolls)
    }

    /// One leading alignment throughout — symbol, copy, value list and
    /// footer — so nothing reads as centred against something else.
    private var explainerContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                UnlimitedHostsSymbol()
                heroContent
            }

            if store.accessState == .free {
                includedRows
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var heroContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heroCopy)
                .font(Typography.ui(size: 17))
                .foregroundStyle(T.fgMuted)
                .fixedSize(horizontal: false, vertical: true)

            // StoreKit's localized product description, when loaded — no
            // placeholder while it is missing.
            if store.accessState == .free,
               let description = store.product?.productDescription,
               !description.isEmpty {
                Text(description)
                    .font(Typography.ui(size: 15))
                    .foregroundStyle(T.fgDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var purchaseFooter: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let noteKind = UnlimitedHostsStateNote.kind(for: store) {
                UnlimitedHostsStateNote(
                    kind: noteKind,
                    onRetry: noteKind == .error ? retryStoreLoad : nil
                )
            }

            if store.accessState == .free {
                UnlimitedHostsPurchaseButton()
            }

            UnlimitedHostsRestoreLink()
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(store.accessState == .checking
                 ? "Tessera will not offer a purchase until existing access is confirmed. Your saved hosts remain available."
                 : "Payment is handled by the App Store. Your saved hosts remain unchanged if you cancel.")
                .font(Typography.ui(size: 12))
                .foregroundStyle(T.fgDim)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var heroCopy: LocalizedStringResource {
        if store.accessState == .checking {
            return "Tessera could not confirm your existing purchase status yet. Retry or restore purchases before saving another host."
        }
        return "Your free host is already saved. Unlock unlimited saved hosts with one purchase — every Tessera feature stays included either way."
    }

    private var includedRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(T.border)
                .frame(height: 0.5)

            VStack(alignment: .leading, spacing: 10) {
                // StoreKit's localized product name when loaded; the static
                // lowercase copy stays as the pre-load fallback.
                let product = store.product?.displayName
                    ?? String(localized: "Unlimited Saved Hosts")
                let devices = String(localized: "iPhone and iPad")
                let subscription = String(localized: "No subscription")

                checkRow(String(localized: "\(product) — the only paid upgrade"),
                         emphasizing: product)
                checkRow(String(localized: "One purchase on your \(devices)"),
                         emphasizing: devices)
                checkRow(String(localized: "\(subscription) and no Tessera account"),
                         emphasizing: subscription)
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(T.border)
                .frame(height: 0.5)
        }
    }

    /// A benefit line whose subject is drawn in the foreground color and whose
    /// surrounding words are muted.
    ///
    /// The whole line is one translatable sentence with the subject as its
    /// only argument, so a language is free to move the subject to the front,
    /// to the end, or to inflect the words around it. Splitting the line into
    /// a muted stem plus a bright tail — the shape this replaced — would pin
    /// English word order into every translation.
    private func checkRow(_ sentence: String, emphasizing subject: String) -> some View {
        var line = AttributedString(sentence)
        line.foregroundColor = T.fgMuted
        if let range = line.range(of: subject) {
            line[range].foregroundColor = T.fg
        }
        return checkRow { Text(line) }
    }

    private func checkRow(_ text: () -> Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "checkmark")
                .font(Typography.ui(size: 15, weight: .semibold))
                .foregroundStyle(T.green)
                .accessibilityHidden(true)

            text()
                .font(Typography.ui(size: 17))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func retryStoreLoad() {
        Task { await store.retryLoad() }
    }
}

// MARK: - Compact repeat-visit limit notice

/// Small factual notice shown when a free customer who already dismissed the
/// full explainer tries to save another host. It never starts a purchase;
/// `view unlimited hosts` asks the parent to open the full sheet.
struct HostLimitNoticeSheet: View {
    let onViewOffer: () -> Void
    let onCancel: () -> Void

    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView { noticeContent }
            .background(T.presentationBg)
            // The offer stays in the body: a long title beside the bar's
            // title and Cancel would truncate both on a phone.
            .modifier(NativeSheetActions(title: Text("Unlimited Saved Hosts"), onCancel: onCancel) { EmptyView() })
            // A form sheet on iPad ignores height detents: fit it to the
            // notice instead of leaving a page of space under three lines.
            .presentationSizing(.form.fitted(horizontal: false, vertical: true))
            .presentationDetents(presentationDetents)
            .presentationContentInteraction(.scrolls)
            .stackBoundary()
    }

    private var noticeContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Free Tessera remembers one host")
                .font(Typography.ui(size: 17, weight: .semibold))
                .foregroundStyle(T.fg)
                .fixedSize(horizontal: false, vertical: true)

            Text("Your saved hosts are unchanged. Edit an existing host, remove saved hosts until a slot is free, or view the one-time unlimited-hosts option.")
                .font(Typography.ui(size: 15))
                .foregroundStyle(T.fgMuted)
                .fixedSize(horizontal: false, vertical: true)

            Btn("View Unlimited Hosts", style: .primary, full: true, action: onViewOffer)
                .padding(.top, 12)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var presentationDetents: Set<PresentationDetent> {
        if UIDevice.current.userInterfaceIdiom == .phone
            || dynamicTypeSize.isAccessibilitySize {
            return [.large]
        }
        return [.height(280), .large]
    }
}

// MARK: - Nearby-setup quota decision

/// Shown while a nearby-setup import waits: the offered batch exceeds the free
/// one-host limit, so the recipient either keeps one route that fits, unlocks
/// unlimited hosts (which resumes the full import), or cancels the transfer.
struct BootstrapQuotaDecisionSheet: View {
    let plan: BootstrapImportPlan
    let remainingFreeSlots: Int
    let showsOfferInitially: Bool
    let onDecision: (BootstrapAdmissionResponse) -> Void

    @Environment(\.designTokens) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(HostAccessStore.self) private var store
    @State private var showsOffer: Bool

    init(
        plan: BootstrapImportPlan,
        remainingFreeSlots: Int,
        showsOfferInitially: Bool = true,
        onDecision: @escaping (BootstrapAdmissionResponse) -> Void
    ) {
        self.plan = plan
        self.remainingFreeSlots = remainingFreeSlots
        self.showsOfferInitially = showsOfferInitially
        self.onDecision = onDecision
        _showsOffer = State(initialValue: showsOfferInitially)
    }

    var body: some View {
        // Same scaffold as the offer sheet: on a landscape phone the route
        // choices scroll with the footer instead of being squeezed above it.
        PurchaseSheetScaffold {
            decisionContent
        } footer: {
            decisionFooter
        }
        .background(T.presentationBg)
        .modifier(NativeSheetActions(title: Text("Choose What to Keep"), onCancel: { onDecision(.cancel) }) { EmptyView() })
        .stackBoundary()
        .presentationSizing(.form)
        .presentationDetents(presentationDetents)
        .presentationContentInteraction(.scrolls)
        .onAppear {
            if showsOfferInitially {
                store.hasSeenUnlimitedHostsOffer = true
            }
            if case .unlimited = store.accessState {
                onDecision(.proceedFull)
            }
        }
        .onChange(of: store.accessState) { _, newState in
            if case .unlimited = newState {
                onDecision(.proceedFull)
            }
        }
    }

    private var decisionContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: explanationText)
                    .font(Typography.ui(size: 12))
                    .foregroundStyle(T.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(plan.routes) { route in
                    routeRow(route)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var decisionFooter: some View {
        VStack(spacing: 12) {
            if showsOffer {
                if let noteKind = UnlimitedHostsStateNote.kind(for: store) {
                    UnlimitedHostsStateNote(
                        kind: noteKind,
                        onRetry: noteKind == .error ? retryStoreLoad : nil
                    )
                }

                UnlimitedHostsPurchaseButton()

                // Restore also resumes the full import when entitlement resolves.
                UnlimitedHostsRestoreLink()
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Btn(style: .primary, full: true, action: {
                    store.hasSeenUnlimitedHostsOffer = true
                    showsOffer = true
                }) {
                    Text("View Unlimited Hosts")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 24)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var explanationText: String {
        String(
            localized: "Free Tessera remembers one host. This nearby setup offered \(plan.newHostIDs.count) hosts — choose one route to keep within the free limit, or unlock unlimited hosts to keep everything.",
            comment: "Nearby-import quota explainer. Pluralized on the number of offered hosts."
        )
    }

    private func retryStoreLoad() {
        Task { await store.retryLoad() }
    }

    private var presentationDetents: Set<PresentationDetent> {
        if UIDevice.current.userInterfaceIdiom == .phone
            || dynamicTypeSize.isAccessibilitySize {
            return [.large]
        }
        return [.height(520), .large]
    }

    private func routeRow(_ route: BootstrapImportPlan.Route) -> some View {
        let closureCount = route.closureHostIDs.count
        let isSelectable = closureCount <= remainingFreeSlots

        return Button {
            onDecision(.restrictTo(route.closureHostIDs))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(route.name)
                        .font(Typography.ui(size: 13))
                        .foregroundStyle(T.fg)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                    Spacer(minLength: 8)

                    if closureCount > 1 {
                        Text("\(closureCount) hosts")
                            .font(Typography.ui(size: 10).monospacedDigit())
                            .foregroundStyle(T.fgDim)
                    }
                }

                Text(route.address)
                    .font(Typography.code(size: 11))
                    .foregroundStyle(T.fgMuted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                if !isSelectable {
                    Text(closureCount > 1 ? "Needs a jump host too" : "No free host slot")
                        .font(Typography.ui(size: 10))
                        .foregroundStyle(T.fgDim)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(T.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(T.border, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!isSelectable)
        .opacity(isSelectable ? 1 : 0.55)
        .accessibilityHint(isSelectable ? "Double-tap to keep only this route" : "Not selectable within the free limit")
    }
}
