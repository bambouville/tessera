// Tessera/Keyboard/ShortcutCheatSheetView.swift
// Keep text at its requested size. Short windows scroll; wide windows use
// contiguous columns, and accessibility sizes use a single reading column.
import SwiftUI

struct ShortcutCheatSheetView: View {
    let sections: [ShortcutCheatSheetSection]
    let material: ChromeMaterial
    let notation: ModifierNotation
    var isPresented = true

    @Environment(\.designTokens) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var contentHeight: CGFloat = 0
    var onCardFrame: (CGRect) -> Void = { _ in }

    private let margin: CGFloat = 16
    private let cardPadding: CGFloat = 18
    private let columnGap: CGFloat = 24

    var body: some View {
        GeometryReader { geometry in
            let width = min(920, max(1, geometry.size.width - margin * 2))
            let height = max(1, geometry.size.height - margin * 2)
            let columns = dynamicTypeSize.isAccessibilitySize ? 1 : min(3, max(1, Int(width / 280)))
            ScrollView(.vertical) {
                card(columnCount: columns)
                    .background {
                        GeometryReader { contentGeometry in
                            Color.clear.preference(key: CheatSheetContentHeight.self, value: contentGeometry.size.height)
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: width)
            .frame(height: contentHeight > 0 ? min(height, contentHeight) : height)
            .floatingGlass(
                material, tint: T.sidebarBg, solidFill: T.panelBg,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(T.borderStrong, lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
            .background {
                GeometryReader { cardGeometry in
                    Color.clear.preference(key: CheatSheetCardFrame.self, value: cardGeometry.frame(in: .global))
                }
            }
            .accessibilityIdentifier("shortcut-cheat-sheet")
            .frame(width: geometry.size.width, height: geometry.size.height)
            .opacity(isPresented ? 1 : 0)
            .scaleEffect(reduceMotion || isPresented ? 1 : 0.97)
            .animation(.easeOut(duration: 0.15), value: isPresented)
        }
        .onPreferenceChange(CheatSheetCardFrame.self, perform: onCardFrame)
        .onPreferenceChange(CheatSheetContentHeight.self) { contentHeight = $0 }
    }

    private func card(columnCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    heading
                    Spacer(minLength: 0)
                    closeHint
                }
                VStack(alignment: .leading, spacing: 4) {
                    heading
                    closeHint
                }
            }
            HStack(alignment: .top, spacing: columnGap) {
                let columns = ShortcutCheatSheetColumns.balanced(sections, count: columnCount)
                ForEach(columns.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(columns[index]) { section in
                            sectionView(section)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .padding(cardPadding)
    }

    private var heading: some View {
        Text("Keyboard Shortcuts")
            .font(Typography.ui(size: 13))
            .foregroundStyle(T.fg)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var closeHint: some View {
        Text("Release \(KeyToken.command.rendered(notation)) to close")
            .font(Typography.ui(size: 10))
            .foregroundStyle(T.fgDim)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func sectionView(_ section: ShortcutCheatSheetSection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: section.title)
                    .tracking(0.8)
                    .foregroundStyle(T.fgFaint)
                if let note = section.note {
                    Text(verbatim: note)
                        .foregroundStyle(T.fgDim)
                }
            }
            .font(Typography.ui(size: 9.5))
            .fixedSize(horizontal: false, vertical: true)

            ForEach(section.rows) { row in
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) { rowTitle(row); rowChord(row) }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            rowTitle(row)
                            Spacer(minLength: 0)
                            rowChord(row).layoutPriority(1)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func rowTitle(_ row: ShortcutCheatSheetRow) -> some View {
        Text(verbatim: row.title)
            .font(Typography.ui(size: 12))
            .foregroundStyle(T.fgMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func rowChord(_ row: ShortcutCheatSheetRow) -> some View {
        Text(verbatim: row.chord)
            .font(Typography.ui(size: 12, weight: .medium))
            .foregroundStyle(T.fg)
            .fixedSize(horizontal: false, vertical: true)
    }

}

// SwiftUI also reduces siblings that set no value (passing the default), so a
// later overlay or background must not erase the one measured value.
private struct CheatSheetContentHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct CheatSheetCardFrame: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// Contiguous partitions preserve registry reading order. Minimize the
/// heaviest column rather than round-robin interleaving unrelated groups.
enum ShortcutCheatSheetColumns {
    static func balanced(_ sections: [ShortcutCheatSheetSection], count: Int) -> [[ShortcutCheatSheetSection]] {
        guard !sections.isEmpty else { return [] }
        let count = min(max(1, count), sections.count)
        let weights = sections.map { $0.rows.count + ($0.note == nil ? 2 : 4) }
        var prefix = [0]
        for weight in weights { prefix.append((prefix.last ?? 0) + weight) }
        var costs = Array(repeating: Array(repeating: Int.max, count: sections.count + 1), count: count + 1)
        var cuts = Array(repeating: Array(repeating: 0, count: sections.count + 1), count: count + 1)
        costs[0][0] = 0
        for column in 1...count {
            for end in column...sections.count {
                for start in (column - 1)..<end where costs[column - 1][start] != Int.max {
                    let cost = max(costs[column - 1][start], prefix[end] - prefix[start])
                    if cost < costs[column][end] {
                        costs[column][end] = cost
                        cuts[column][end] = start
                    }
                }
            }
        }
        var columns: [[ShortcutCheatSheetSection]] = []
        var end = sections.count
        for column in stride(from: count, through: 1, by: -1) {
            let start = cuts[column][end]
            columns.insert(Array(sections[start..<end]), at: 0)
            end = start
        }
        return columns
    }
}

#Preview {
    ShortcutCheatSheetView(
        sections: ShortcutCheatSheet.sections(store: nil, notation: .glyph),
        material: .frosted, notation: .glyph
    )
    .environment(\.designTokens, DesignTokens.make(mode: .dark, accent: .blue))
}
