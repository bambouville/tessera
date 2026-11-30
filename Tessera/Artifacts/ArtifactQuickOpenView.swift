import SwiftUI
import TesseraArtifactsCore

/// A phone's address entry, in a sheet above the keyboard: the open field
/// for a new tab, or a tab's address to edit. The toolbar's inline field on
/// wider layouts shares its entry and rows.
@MainActor
struct ArtifactQuickOpenView: View {
    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss
    @State private var entry: ArtifactAddressEntry
    let store: any ArtifactsBrowserStore
    let onOpened: (String) -> Void

    init(store: any ArtifactsBrowserStore, request: ArtifactAddressEditRequest, onOpened: @escaping (String) -> Void) {
        self.store = store
        self.onOpened = onOpened
        _entry = State(initialValue: ArtifactAddressEntry(request))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let host = store.quickOpenHosts.first(where: { $0.id == entry.request.currentHostID }) {
                Text("On \(host.label)").font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            field
            ArtifactAddressSuggestionList(store: store, entry: entry) { suggestion in
                entry.submit(suggestion, store: store, onOpened: opened, onKeep: { dismiss() })
            }
        }
        .modifier(ArtifactQuickOpenBackground())
        .modifier(NativeSheetActions(title: Text(title), onCancel: { dismiss() }) {
            Button(action: submit) {
                if entry.isOpening { ProgressView() } else { Text("Open") }
            }
            .modifier(NativeButtonStyle(prominent: true))
            .disabled(!entry.canSubmit || entry.isOpening)
            .accessibilityIdentifier("artifacts-quick-open-submit")
        })
        .presentationDetents([.large])
        .stackBoundary()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artifacts-quick-open")
        .onAppear { entry.updateSuggestions(store) }
        .onChange(of: entry.input) { _, _ in entry.updateSuggestions(store) }
        .onChange(of: entry.suggestionSnapshot.revision) { _, _ in entry.updateSuggestions(store) }
        .onDisappear { entry.cancel() }
    }

    private var title: LocalizedStringKey {
        if case .navigate = entry.request.placement { return "Edit Address" }
        return "New Tab"
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(T.fgDim)
            ArtifactAddressField(
                text: Binding(get: { entry.input }, set: { entry.input = $0 }),
                placeholder: String(localized: "Host:path or a port"),
                focusToken: entry.request.id,
                selectsAll: !entry.carriesDraft,
                onSubmit: submit,
                onCancel: { dismiss() },
                onMove: { entry.moveSelection($0) },
                identifier: "artifacts-quick-open-input"
            )
            .frame(minHeight: 44)
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .background(T.inputBg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(T.border, lineWidth: 0.5))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func submit() {
        entry.submit(store, onOpened: opened, onKeep: { dismiss() })
    }

    private func opened(_ id: String) {
        onOpened(id)
        dismiss()
    }
}

/// Let the system own the sheet's Liquid Glass rim, rather than nesting
/// another glass card inside it or covering it with a canvas.
private struct ArtifactQuickOpenBackground: ViewModifier {
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.presentationBackground(T.opaquePanelBg)
        } else {
            switch (appearance?.chromeMaterial ?? .highestSupported).resolved {
            case .liquidGlass:
                content
            case .frosted:
                content.presentationBackground(.regularMaterial)
            case .solid:
                content.presentationBackground(T.opaquePanelBg)
            }
        }
    }
}
