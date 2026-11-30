// Tessera/Settings/ShortcutsEditorView.swift
// The keymap editor: one table for built-in actions and the user's own
// shortcuts, plus the chord recorder they share.
//
// Pushed from Keyboard & Input; the recorder and custom editor use Form sheets.
import SwiftUI
import SwiftData
import UIKit

// MARK: - Summary card (lives in keyboard & input)

/// Replaces the old read-only `ShortcutLegend`. States what's bound and opens
/// the editor; the full list now lives behind it.
struct ShortcutsSummaryCard: View {
    @Environment(ShortcutStore.self) private var store

    var body: some View {
        Group {
            NavigationLink {
                ShortcutsEditorView()
            } label: {
                LabeledContent {
                    Text("\(store.changedCount) changed from default")
                } label: {
                    Text("Keyboard Shortcuts")
                }
            }
            .accessibilityIdentifier("shortcuts-customize")
            LabeledContent("Bound", value: "\(ShortcutAction.allCases.count)")
            LabeledContent("Changed", value: "\(store.changedCount)")
            LabeledContent("Custom", value: "\(store.customShortcuts.count)")
        }
    }
}

// MARK: - Editor sheet

struct ShortcutsEditorView: View {
    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss
    @Environment(ShortcutStore.self) private var store
    @Environment(AppearancePreferences.self) private var appearance

    @State private var selectedGroup: ShortcutGroup?
    @State private var search = ""
    @State private var recording: RecordTarget?
    @State private var editingCustom: CustomShortcut?
    @State private var confirmRestore = false

    /// What the recorder is currently recording *for* — a built-in action or a
    /// custom shortcut being edited.
    enum RecordTarget: Identifiable {
        case action(ShortcutAction)
        case custom(UUID)
        var id: String {
            switch self {
            case .action(let a): return a.rawValue
            case .custom(let id): return id.uuidString
            }
        }
    }

    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    var body: some View {
        Form {
            Section("Shortcuts") {
                TextField("Filter by name or key…", text: $search).autocorrectionDisabled()
                Picker("Group", selection: $selectedGroup) {
                    Text("All").tag(Optional<ShortcutGroup>.none)
                    ForEach(ShortcutGroup.allCases) { group in
                        Text(group.title).tag(Optional(group))
                    }
                }
                .pickerStyle(.menu)
            }
            ForEach(visibleGroups) { group in
                Section {
                    if group == .custom {
                        ForEach(filteredCustoms) { shortcut in customRow(shortcut) }
                        if filteredCustoms.isEmpty { emptyCustomHint }
                    } else {
                        ForEach(filteredActions(in: group)) { action in actionRow(action) }
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    if let note = groupNote(group) { Text(note) }
                }
            }
            remoteSection
            Section {
                Button("+ Custom Shortcut") {
                    editingCustom = CustomShortcut(name: "", tokens: [])
                }
                .accessibilityIdentifier("add-custom-shortcut")
                restoreDefaultsButton
            } footer: {
                if !hardwareKeyboardAttached { Text("Connect a hardware keyboard to record chords") }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Shortcuts")
        .stackBoundary()
        .sheet(item: $recording) { target in
            ChordRecorderSheet(target: target) { binding in
                apply(binding, to: target)
            }
            .environment(store)
            .environment(appearance)
            .environment(\.designTokens, T)
        }
        .sheet(item: $editingCustom) { shortcut in
            CustomShortcutEditorView(shortcut: shortcut)
                .environment(store)
                .environment(appearance)
                .environment(\.designTokens, T)
        }
    }

    // MARK: header / footer

    private var restoreDefaultsButton: some View {
        Button("Restore All Defaults", role: .destructive) { confirmRestore = true }
            .disabled(store.changedCount == 0)
        .confirmationDialog(
            "Restore Every Shortcut to Its Default?",
            isPresented: $confirmRestore,
            titleVisibility: .visible
        ) {
            Button("Restore \(store.changedCount) Changed", role: .destructive) {
                store.restoreAllDefaults()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your custom shortcuts are not affected.")
        }
    }

    private var visibleGroups: [ShortcutGroup] {
        if let selectedGroup { return [selectedGroup] }
        return ShortcutGroup.allCases
    }

    private func groupNote(_ group: ShortcutGroup) -> String? {
        switch group {
        case .tmux:  return String(localized: "— Live only while a tmux session is attached")
        case .panes: return String(localized: "— Live once a window holds more than one pane")
        case .artifacts: return String(localized: "— Live while the Artifacts browser has focus")
        case .custom: return String(localized: "— Yours")
        default: return nil
        }
    }

    private func filteredActions(in group: ShortcutGroup) -> [ShortcutAction] {
        ShortcutAction.actions(in: group).filter(matchesSearch)
    }

    private var filteredCustoms: [CustomShortcut] {
        guard !search.isEmpty else { return store.customShortcuts }
        return store.customShortcuts.filter {
            $0.name.localizedCaseInsensitiveContains(search)
        }
    }

    private func matchesSearch(_ action: ShortcutAction) -> Bool {
        guard !search.isEmpty else { return true }
        if action.title.localizedCaseInsensitiveContains(search) { return true }
        if let binding = store.binding(for: action) {
            let notation = appearance.modifierNotation
            if binding.rendered(notation).localizedCaseInsensitiveContains(search) { return true }
        }
        return false
    }

    // MARK: rows

    private func actionRow(_ action: ShortcutAction) -> some View {
        let binding = store.binding(for: action)
        let changed = store.isCustomized(action)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                recording = .action(action)
            } label: {
                LabeledContent {
                    Text(verbatim: binding?.rendered(appearance.modifierNotation) ?? "—")
                        .foregroundStyle(.secondary)
                } label: {
                    Text(action.title).foregroundStyle(.primary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityLabel("Record \(action.title)")
            if let detail = action.detail {
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            if action.isDigitBlock { Text(verbatim: "1–9").font(.footnote) }
            Text(changed ? "Changed" : "Default").font(.footnote).foregroundStyle(.secondary)
            if changed {
                Button("Reset \(action.title)", role: .destructive) { store.resetToDefault(action) }
            } else if binding != nil {
                Button("Unbind \(action.title)", role: .destructive) { store.setBinding(nil, for: action) }
            }
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("shortcut-row-\(action.rawValue)")
    }

    private func customRow(_ shortcut: CustomShortcut) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                editingCustom = shortcut
            } label: {
                LabeledContent {
                    if let binding = shortcut.binding {
                        Text(verbatim: binding.rendered(appearance.modifierNotation)).foregroundStyle(.secondary)
                    }
                } label: {
                    Text(shortcut.name.isEmpty ? String(localized: "Untitled") : shortcut.name).foregroundStyle(.primary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityLabel("Edit \(shortcut.name)")
            Text(customDetail(shortcut)).font(.footnote).foregroundStyle(.secondary)
            if shortcut.chipLabel != nil { ChipBadge(item: .custom(shortcut)) }
            Button("Delete \(shortcut.name)", role: .destructive) {
                appearance.accessoryBarKeys = AccessoryBarPlacement.removing(
                    chipRawID: shortcut.chipRawID, from: appearance.accessoryBarKeys
                )
                store.delete(shortcut)
            }
        }
        .buttonStyle(.borderless)
    }

    private func customDetail(_ shortcut: CustomShortcut) -> String {
        var parts: [String] = []
        let summary = shortcut.tokens.plainSummary
        if !summary.isEmpty { parts.append(String(localized: "Sends \(summary)")) }
        if shortcut.tokens.endsWithReturn { parts.append(String(localized: "Runs immediately")) }
        parts.append(shortcut.scope.summary)
        return parts.joined(separator: " · ")
    }

    private var emptyCustomHint: some View {
        Text("Nothing yet — a custom shortcut sends text or keys to the remote, from a chord, a bar chip, or both.")
            .font(Typography.ui(size: 11))
            .foregroundStyle(T.fgDim)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
    }

    /// Named explicitly rather than left out: these chords are real, users press
    /// them, and "why can't I rebind ⌥←" deserves an answer in the same table.
    @ViewBuilder
    private var remoteSection: some View {
        if selectedGroup == nil && search.isEmpty {
            Section {
                ForEach(Self.remoteRows, id: \.id) { row in
                    LabeledContent {
                        if let display = row.keys { Text(display.rendered(appearance.modifierNotation)) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(row.label)
                            if let note = row.note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                }
            } header: {
                Text("Sent to the Shell")
            } footer: {
                Text("— Not app shortcuts")
            }
        }
    }

    private struct RemoteRow: Identifiable {
        let label: LocalizedStringResource
        let note: LocalizedStringResource?
        let keys: ChordDisplay?

        /// Keyed on the untranslated literal so row identity is stable
        /// across languages.
        var id: String { String(describing: label.key) }
    }

    private static let remoteRows: [RemoteRow] = [
        RemoteRow(
            label: "Previous / Next Word",
            note: "Natural text editing writes these to the remote — the app never sees them",
            keys: .pair(ChordPair(first: Chord([.option], .left), second: Chord([.option], .right)))
        ),
        RemoteRow(label: "Start / End of Line", note: nil,
                  keys: .pair(ChordPair(first: Chord([.command], .left), second: Chord([.command], .right)))),
        RemoteRow(label: "Delete Word Left", note: nil, keys: .one(Chord([.option], .delete))),
        RemoteRow(
            label: "Every Bare and ⌃-Prefixed Key",
            note: "The terminal owns them — that's why app shortcuts must include ⌘",
            keys: nil
        ),
    ]


    private var hardwareKeyboardAttached: Bool { HardwareKeyboard.isAttached }

    private func apply(_ binding: KeyBinding?, to target: RecordTarget) {
        switch target {
        case .action(let action):
            store.setBinding(binding, for: action)
        case .custom(let id):
            guard var shortcut = store.customShortcuts.first(where: { $0.id == id }) else { return }
            shortcut.binding = binding
            store.upsert(shortcut)
        }
    }
}

// MARK: - Small shared views

struct KeycapView: View {
    /// Key notation — `⌘`, `esc`, `F5`. Never translated.
    let text: String
    var ghost: Bool = false
    @Environment(\.designTokens) private var T

    var body: some View {
        Text(verbatim: text)
            .font(Typography.ui(size: 11.5, weight: .medium))
            .foregroundStyle(ghost ? T.fgFaint : T.fg)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .background(ghost ? Color.clear : T.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(
                        ghost ? T.border : T.borderStrong,
                        style: StrokeStyle(lineWidth: 1, dash: ghost ? [3, 2] : [])
                    )
            )
    }
}

/// A miniature of how a custom shortcut's chip looks on the bar.
struct ChipBadge: View {
    let item: AccessoryBarItem
    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance

    var body: some View {
        Group {
            switch item.label(appearance.modifierNotation) {
            case .text(let text):
                Text(verbatim: text).font(Typography.ui(size: 11, weight: .medium))
            case .symbol(let name):
                Image(systemName: name).font(.system(size: 13, weight: .medium))
            }
        }
        .foregroundStyle(T.green)
        .frame(minWidth: 30, minHeight: 26)
        .padding(.horizontal, 7)
        .background(T.green.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(T.green.opacity(0.45), lineWidth: 1))
    }
}

/// Whether a hardware keyboard is attached right now.
///
/// The gate for chord editing is deliberately this and not the device idiom:
/// an iPad in portrait with no Magic Keyboard has exactly the problem an iPhone
/// does, and an iPhone with one attached has none of it.
enum HardwareKeyboard {
    static var isAttached: Bool {
        GCKeyboardShim.isConnected
    }
}
