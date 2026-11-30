// Tessera/Settings/KeyboardSettingsView.swift
// §14.8 — accessory bar editor + modifier behavior + input preferences.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct KeyboardSettingsView: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.designTokens) private var T

    private var isPhone: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    var body: some View {
        @Bindable var appearance = appearance

        Form {

            SettingsFormToggle(
                title: "Natural Text Editing",
                subtitle: "Mac-style word, line, and delete shortcuts in shells and terminal apps",
                isOn: $appearance.naturalTextEditingEnabled
            )

            SettingsFormToggle(
                title: "Show Accessory Bar",
                subtitle: "Row of special keys above the on-screen keyboard",
                isOn: $appearance.showAccessoryBar
            )

            SettingsFormToggle(
                title: "Resize Terminal with Keyboard",
                subtitle: "Reflow terminal rows when the software keyboard appears or hides",
                isOn: $appearance.resizeTerminalWithKeyboard
            )

            Section("Accessory Bar") {
                NavigationLink("Accessory Bar Layout") {
                    Form { AccessoryBarEditor() }
                        .formStyle(.grouped)
                        .navigationTitle("Accessory Bar Layout")
                        .stackBoundary()
                }
            }

            Section {
                Picker("Modifier Behavior", selection: $appearance.modifierBehavior) {
                    Text("One-Shot").tag("oneShot")
                    Text("Sticky").tag("sticky")
                }
                .pickerStyle(.menu)
                Picker("Modifier Notation", selection: $appearance.modifierNotation) {
                    ForEach(ModifierNotation.allCases) { notation in
                        Text(notation.label).tag(notation)
                            .accessibilityIdentifier("modifier-notation-\(notation.rawValue)")
                    }
                }
                .pickerStyle(.menu)
                VStack(alignment: .leading) {
                    Text(Chord.cmd("n").rendered(appearance.modifierNotation))
                    Text(Chord.cmdShift("e").rendered(appearance.modifierNotation))
                    Text(Chord([.option], .left).rendered(appearance.modifierNotation))
                    Text(Chord([.command], .return).rendered(appearance.modifierNotation))
                }
                .accessibilityIdentifier("modifier-notation-preview")
            } header: {
                Text("Modifiers")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("One-shot: tap \(KeyToken.control.rendered(appearance.modifierNotation)), then a key — modifier auto-clears after one press · sticky: tap to lock the modifier, tap again to release")
                    Text("How modifier keys are written everywhere in the app — the accessory bar, the shortcut list, window tabs, and hints")
                }
            }

            SettingsFormToggle(
                title: "Hold \(KeyToken.command.rendered(appearance.modifierNotation)) for Shortcuts",
                subtitle: "With a hardware keyboard, hold \(KeyToken.command.rendered(appearance.modifierNotation)) for a moment to see every shortcut — let go to hide it",
                isOn: $appearance.shortcutCheatSheetEnabled
            )

            // Was an iPad-only read-only legend. Gated on nothing now: the
            // list is worth reading on iPhone too, and chord *editing* gates on
            // a hardware keyboard being attached rather than on the idiom.
            SettingsFormField(label: "Shortcuts", sub: "Remap any app shortcut · add your own") {
                ShortcutsSummaryCard()
            }
        }
        .formStyle(.grouped)
        .stackBoundary()
    }
}

private struct AccessoryBarEditor: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(ShortcutStore.self) private var shortcutStore
    @Environment(\.designTokens) private var T

    @State private var confirmRestore = false

    var body: some View {
        Group {
            previewCard
            paletteCard
            Section {
                Button("Restore Defaults", role: .destructive) { confirmRestore = true }
                    .confirmationDialog("Restore Defaults", isPresented: $confirmRestore, titleVisibility: .visible) {
                        Button("Restore Defaults", role: .destructive) {
                            appearance.accessoryBarKeys = AccessoryChip.defaultBarOrder.map(\.rawValue)
                        }
                        Button("Cancel", role: .cancel) {}
                    }
            } footer: {
                Text("Tap a palette chip to add · tap a preview chip to remove · long-press a preview chip to drag-reorder · dimmed palette entries are already on the bar\nshortcuts you write appear under Your Shortcuts — add one from Keyboard Shortcuts above\n⌘ is different from the other modifiers: it runs a Tessera shortcut instead of sending anything to the remote, so app shortcuts work without a hardware keyboard")
            }
        }
        .stackBoundary()
    }

    // MARK: preview

    private var previewCard: some View {
        @Bindable var appearance = appearance
        return Section("Preview") {
            ScrollView(.horizontal, showsIndicators: false) {
                DraggableChipBar(
                    keys: $appearance.accessoryBarKeys,
                    trashEnabled: false,
                    trashColor: T.red,
                    onTap: { item in
                        appearance.accessoryBarKeys.removeAll { $0 == item.rawID }
                    },
                    resolve: { raw in
                        AccessoryBarItem.resolve(raw) { shortcutStore.customShortcut(withChipRawID: $0) }
                    }
                ) { item, lifted, _ in
                    ChipLabel(item: item, style: lifted ? .lifted : .preview, accent: T.accent, dim: false)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("accessory-bar-preview")
            .overlay(alignment: .trailing) {
                AccessoryBarOverflowFade(background: T.panelBg)
            }
        }
    }

    // MARK: palette

    private var paletteCard: some View {
        Group {
            // Yours first: it's the section a user goes looking for, and the
            // only one whose contents they authored.
            if !customItems.isEmpty {
                paletteSection("Your Shortcuts", items: customItems)
            }
            paletteSection("Navigation", chips: navChips)
            paletteSection("Modifiers", chips: modifierChips)
            paletteSection("Control Shortcuts", chips: controlChips)
            paletteSection("Function Keys", chips: fkeyChips)
            paletteSection("Symbols", chips: symbolChips)
        }
    }

    private func paletteSection(_ title: LocalizedStringKey, chips: [AccessoryChip]) -> some View {
        paletteSection(title, items: chips.map(AccessoryBarItem.chip))
    }

    private func paletteSection(_ title: LocalizedStringKey, items: [AccessoryBarItem]) -> some View {
        Section {
            FlowChipRow(items: items, current: Set(appearance.accessoryBarKeys), accent: T.accent) { item in
                add(item)
            }
        } header: {
            Text(title)
        }
    }

    private func add(_ item: AccessoryBarItem) {
        let raw = item.rawID
        if !appearance.accessoryBarKeys.contains(raw) {
            appearance.accessoryBarKeys.append(raw)
        }
    }

    /// Every custom shortcut is offered, not only the ones saved with a chip
    /// label. One without a label still renders — `AccessoryBarItem` falls back
    /// to the shortcut's name — and refusing to list it would leave a user who
    /// built a chord-only shortcut with no way to also put it on the bar.
    private var customItems: [AccessoryBarItem] {
        shortcutStore.customShortcuts.map(AccessoryBarItem.custom)
    }

    // Chip catalogs by category. Single source of truth lives in
    // AccessoryChip; here we just group for the palette UI.
    private let navChips: [AccessoryChip] = [.esc, .enter, .tab, .left, .down, .up, .right, .home, .end, .pgup, .pgdn]
    private let modifierChips: [AccessoryChip] = [.ctrl, .alt, .shift, .cmd]
    private let controlChips: [AccessoryChip] = [.ctrlC, .ctrlJ, .ctrlL]
    private let fkeyChips: [AccessoryChip] = [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12]
    private let symbolChips: [AccessoryChip] = [.pipe, .tilde, .slash, .backslash, .dollar, .lbrace, .rbrace, .lbracket, .rbracket, .lt, .gt]
}

// MARK: - Chip label (used by preview, palette, and drag preview)

private enum ChipStyle {
    case preview    // chip in the live preview bar
    case palette    // chip in the palette (tap to add)
    case lifted     // chip in flight during drag
}

private struct ChipLabel: View {
    let item: AccessoryBarItem
    let style: ChipStyle
    let accent: Color
    let dim: Bool

    init(chip: AccessoryChip, style: ChipStyle, accent: Color, dim: Bool) {
        self.init(item: .chip(chip), style: style, accent: accent, dim: dim)
    }

    init(item: AccessoryBarItem, style: ChipStyle, accent: Color, dim: Bool) {
        self.item = item
        self.style = style
        self.accent = accent
        self.dim = dim
    }

    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance

    private var resolvedLabel: AccessoryBarItemLabel { item.label(appearance.modifierNotation) }

    var body: some View {
        labelView
            .font(Typography.ui(size: chipFontSize, weight: .medium))
            .foregroundStyle(foreground)
            .frame(minWidth: 44, minHeight: 44)
            .padding(.horizontal, 10)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(border, lineWidth: 1)
            )
            .opacity(dim ? 0.35 : 1)
            .shadow(color: style == .lifted ? Color.black.opacity(0.4) : .clear, radius: 8, x: 0, y: 4)
            .scaleEffect(style == .lifted ? 1.06 : 1)
    }

    @ViewBuilder
    private var labelView: some View {
        switch resolvedLabel {
        case .text(let text):
            Text(text)
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 14, weight: .medium))
        }
    }

    private var chipFontSize: CGFloat {
        resolvedLabel.isLong ? 11 : 13
    }

    private var foreground: Color {
        switch style {
        case .preview, .palette:
            return T.fg
        case .lifted:
            return accent
        }
    }

    private var background: Color {
        switch style {
        case .preview:
            return T.inputBg
        case .palette:
            return T.inputBgSoft
        case .lifted:
            return accent.opacity(0.20)
        }
    }

    private var border: Color {
        switch style {
        case .preview, .palette:
            return T.border
        case .lifted:
            return accent
        }
    }
}

// MARK: - Palette flow row (taps add chip)

private struct FlowChipRow: View {
    let items: [AccessoryBarItem]
    let current: Set<String>
    let accent: Color
    let onTap: (AccessoryBarItem) -> Void

    @Environment(\.designTokens) private var T

    var body: some View {
        HFlow(spacing: 6, runSpacing: 6) {
            ForEach(items) { item in
                let isCurrent = current.contains(item.rawID)
                Button {
                    if !isCurrent { onTap(item) }
                } label: {
                    ChipLabel(item: item, style: .palette, accent: accent, dim: isCurrent)
                }
                .buttonStyle(.plain)
                .disabled(isCurrent)
                .accessibilityLabel(item.accessibilityLabel)
            }
        }
    }
}

/// Minimal flow layout: lays children left-to-right, wraps to a new line
/// when content runs out of width. Avoids pulling in iOS 16's `Layout`
/// machinery for a 30-line need.
private struct HFlow: Layout {
    var spacing: CGFloat = 6
    var runSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = computeRows(subviews: subviews, maxWidth: width)
        let height = rows.reduce(CGFloat(0)) { acc, row in
            acc + (acc == 0 ? 0 : runSpacing) + row.height
        }
        let usedWidth = rows.map(\.width).max() ?? 0
        return CGSize(width: min(width, max(usedWidth, 0)), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = bounds.width
        let rows = computeRows(subviews: subviews, maxWidth: width)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + runSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func computeRows(subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let lastIdx = rows.count - 1
            let projected = rows[lastIdx].width + (rows[lastIdx].indices.isEmpty ? 0 : spacing) + size.width
            if projected > maxWidth, !rows[lastIdx].indices.isEmpty {
                rows.append(Row())
            }
            let i = rows.count - 1
            rows[i].indices.append(index)
            rows[i].width += (rows[i].indices.count == 1 ? 0 : spacing) + size.width
            rows[i].height = max(rows[i].height, size.height)
        }
        return rows
    }
}
