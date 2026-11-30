// Tessera/Settings/CustomShortcutEditorView.swift
// Define a shortcut of your own: what it's called, what fires it, what it
// sends, and where it applies.
//
// The token field is literal-first by design. The swipe pad's `MacroEncoder`
// spec language looks like the obvious fit and isn't — it strips every space
// and matches the bare words `tab`/`esc` anywhere, so "crontab -l" encodes as
// "cron"<TAB>"-l". Here text stays text and special keys are separate chips,
// so there is no grammar to get wrong. See CustomShortcut.swift.
import SwiftUI
import SwiftData

struct CustomShortcutEditorView: View {
    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss
    @Environment(ShortcutStore.self) private var store
    @Environment(AppearancePreferences.self) private var appearance

    @Query(sort: \PersistedHost.name) private var hosts: [PersistedHost]

    @State private var draft: CustomShortcut
    @State private var wantsChord: Bool
    @State private var wantsChip: Bool
    @State private var labelMode: LabelMode
    @State private var symbolName: String
    @State private var chipText: String
    @State private var bodyText: String
    @State private var trailingReturn: Bool
    @State private var scopeKind: ScopeKind
    @State private var processMatch: String
    @State private var selectedHosts: Set<UUID>
    @State private var recording = false

    private enum LabelMode: String, CaseIterable, Identifiable {
        case icon, text
        var id: String { rawValue }
    }

    private enum ScopeKind: String, CaseIterable, Identifiable {
        case everywhere, hosts, process
        var id: String { rawValue }
        var title: String {
            switch self {
            case .everywhere: return String(localized: "Everywhere")
            case .hosts:      return String(localized: "These Hosts")
            case .process:    return String(localized: "This Program")
            }
        }
        var caption: String {
            switch self {
            case .everywhere: return String(localized: "Every session, every transport")
            case .hosts:      return String(localized: "Pick the Hosts It Applies To")
            case .process:    return String(localized: "Match the foreground process")
            }
        }
    }

    /// Stand-ins that read as terminal work. The picker is a curated strip
    /// rather than all 5,000 SF Symbols — a search field over the full set is
    /// a bigger surface than this feature needs, and any character can still be
    /// typed in text mode (including an emoji).
    private static let curatedSymbols = [
        "arrow.clockwise", "doc.text", "flag", "number", "doc.on.doc",
        "gearshape", "cylinder.split.1x2", "arrow.down.circle", "star",
        "checkmark", "xmark", "play.fill", "power", "bolt",
        "terminal", "hammer", "shippingbox", "leaf",
    ]

    init(shortcut: CustomShortcut) {
        _draft = State(initialValue: shortcut)
        _wantsChord = State(initialValue: shortcut.binding != nil)
        _wantsChip = State(initialValue: shortcut.chipLabel != nil || shortcut.binding == nil)

        switch shortcut.chipLabel {
        case .symbol(let name):
            _labelMode = State(initialValue: .icon)
            _symbolName = State(initialValue: name)
            _chipText = State(initialValue: "")
        case .text(let text), .character(let text):
            _labelMode = State(initialValue: .text)
            _symbolName = State(initialValue: "arrow.clockwise")
            _chipText = State(initialValue: text)
        case .none:
            _labelMode = State(initialValue: .icon)
            _symbolName = State(initialValue: "arrow.clockwise")
            _chipText = State(initialValue: "")
        }

        // Round-trip the token array back into an editable string. Anything
        // that isn't a trailing return is shown literally; richer sequences
        // keep their tokens and are edited as text.
        var tokens = shortcut.tokens
        var endsWithReturn = false
        if case .returnKey = tokens.last {
            endsWithReturn = true
            tokens.removeLast()
        }
        _trailingReturn = State(initialValue: endsWithReturn)
        _bodyText = State(initialValue: tokens.map(\.displayLabel).joined())

        switch shortcut.scope {
        case .everywhere:
            _scopeKind = State(initialValue: .everywhere)
            _processMatch = State(initialValue: "")
            _selectedHosts = State(initialValue: [])
        case .hosts(let ids):
            _scopeKind = State(initialValue: .hosts)
            _processMatch = State(initialValue: "")
            _selectedHosts = State(initialValue: Set(ids))
        case .process(let match):
            _scopeKind = State(initialValue: .process)
            _processMatch = State(initialValue: match)
            _selectedHosts = State(initialValue: [])
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                nameField
                triggerSection
                actionSection
                scopeSection
            }
            .formStyle(.grouped)
            .navigationTitle("Custom Shortcut").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .modifier(NativeButtonStyle(prominent: true))
                        .disabled(!canSave).accessibilityIdentifier("save-custom-shortcut")
                }
            }.stackBoundary()
        }
        .sheet(isPresented: $recording) {
            ChordRecorderSheet(target: .custom(draft.id)) { binding in
                draft.binding = binding
                wantsChord = binding != nil
            }
            .environment(store)
            .environment(appearance)
            .environment(\.designTokens, T)
        }
    }

    // MARK: name

    private var nameField: some View {
        Section("Name") {
            TextField("Tail the deploy log", text: $draft.name)
                .font(.body)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("custom-shortcut-name")
            // Not decoration: an icon chip carries no readable text, so this is
            // what VoiceOver announces for it.
            caption("Also the VoiceOver label for its chip.")
        }
    }

    // MARK: trigger

    private var triggerSection: some View {
        Section("Trigger") {

            Toggle("Keyboard Shortcut", isOn: $wantsChord)
            if let binding = draft.binding {
                Text(verbatim: binding.rendered(appearance.modifierNotation))
            }
            if wantsChord {
                Button(draft.binding == nil ? "Record…" : "Change…") { recording = true }
                    .disabled(!HardwareKeyboard.isAttached)
            }

            if wantsChord && !HardwareKeyboard.isAttached {
                caption("Connect a hardware keyboard to record a chord. The chip below works without one.")
            }

            Toggle(isOn: $wantsChip) {
                Text("Accessory Bar Chip")
                    .font(.body)
                    .foregroundStyle(T.fg)
            }
            .toggleStyle(.switch)
            .tint(T.accent)

            if wantsChip { chipLabelEditor }

            if !wantsChord && !wantsChip {
                caption("At least one trigger is required — a shortcut with neither can never run.")
                    .foregroundStyle(T.amber)
            }
        }
    }

    private var chipLabelEditor: some View {
        Group {
            Picker("Chip Label", selection: $labelMode) {
                Text("Icon").tag(LabelMode.icon)
                Text("Text").tag(LabelMode.text)
            }
            .pickerStyle(.menu)
            LabeledContent("On the Bar") { ChipBadge(item: .custom(previewShortcut)) }
            if labelMode == .icon {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 6)], spacing: 6) {
                    ForEach(Self.curatedSymbols, id: \.self) { name in
                        Button { symbolName = name } label: {
                            Image(systemName: name)
                                .font(.body)
                                .foregroundStyle(symbolName == name ? Color.accentColor : .primary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(name)
                        .accessibilityAddTraits(symbolName == name ? .isSelected : [])
                    }
                }
                caption("Monochrome SF Symbols — they tint with the theme, which is what keeps the bar reading as chrome. Want an emoji instead? Switch to text and type one.")
            } else {
                TextField(chipSample, text: $chipText)
                caption("6 characters fit at 44pt · an emoji counts as one")
                caption("Falls back to the first 6 characters of the name if left empty.")
            }
        }
    }

    // MARK: action

    // Sample values, not prose: a chip glyph, a shell command, a process
    // name. They must read the same in every language, so they go through
    // `TextField`'s StringProtocol overload instead of being extracted.
    private let chipSample = "deploy"
    private let bodySample = "tail -f /var/log/deploy.log"
    private let processSample = "claude"

    private var actionSection: some View {
        Section("Sends") {

            TextField(bodySample, text: $bodyText, axis: .vertical)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .literalTextInput()
                .accessibilityIdentifier("custom-shortcut-body")

            typographicPunctuationNote(for: $bodyText)
            caption("Typed literally, spaces included.")

            Toggle(isOn: $trailingReturn) {
                Text("Press Return Afterwards")
                    .font(.body)
                    .foregroundStyle(T.fg)
            }
            .toggleStyle(.switch)
            .tint(T.accent)

            if trailingReturn && !bodyText.isEmpty {
                caption("Runs immediately when triggered.")
                    .foregroundStyle(T.amber)
            }

            byteReadout
        }
    }

    /// Shows exactly what goes on the wire. Cheap to render and it makes the
    /// literal-text promise checkable instead of a claim.
    private var byteReadout: some View {
        let bytes = currentTokens.encoded(applicationCursor: false)
        return VStack(alignment: .leading, spacing: 4) {
            Text(bytes.map { String(format: "%02X", $0) }.joined(separator: " "))
                .font(Typography.code(size: 10.5))
                .foregroundStyle(T.green)
                .lineLimit(3)
            Text("\(bytes.count) bytes")
                .font(.body.monospacedDigit())
                .foregroundStyle(T.fgDim)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: scope

    private var scopeSection: some View {
        Section("Where It Applies") {

            Picker("Where It Applies", selection: $scopeKind) {
                ForEach(ScopeKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.menu)

            caption(resolved: scopeKind.caption)

            switch scopeKind {
            case .everywhere:
                EmptyView()
            case .hosts:
                hostPicker
            case .process:
                VStack(alignment: .leading, spacing: 6) {
                    TextField(processSample, text: $processMatch)
                        .font(.system(.body, design: .monospaced))
                        .textFieldStyle(.plain)
                        .literalTextInput()
                    typographicPunctuationNote(for: $processMatch)
                    caption("Literal process name, or a `regex:` prefix — the same matcher swipe-pad profiles use, so an \"approve\" shortcut exists only while an agent is in the foreground.")
                }
            }
        }
    }

    private var hostPicker: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(hosts, id: \.id) { host in
                Button {
                    if selectedHosts.contains(host.id) {
                        selectedHosts.remove(host.id)
                    } else {
                        selectedHosts.insert(host.id)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: selectedHosts.contains(host.id) ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13))
                            .foregroundStyle(selectedHosts.contains(host.id) ? T.accent : T.fgDim)
                        Text(host.name)
                            .font(.body)
                            .foregroundStyle(T.fg)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

            }
            if hosts.isEmpty {
                caption("No saved hosts yet.").padding(.vertical, 8)
            }
        }
    }

    // MARK: derived state

    private var currentTokens: [ShortcutToken] {
        var tokens: [ShortcutToken] = []
        if !bodyText.isEmpty { tokens.append(.text(bodyText)) }
        if trailingReturn { tokens.append(.returnKey) }
        return tokens
    }

    private var resolvedChipLabel: ChipLabelKind? {
        guard wantsChip else { return nil }
        switch labelMode {
        case .icon:
            return .symbol(symbolName)
        case .text:
            let text = chipText.isEmpty ? String(draft.name.prefix(6)) : chipText
            // A single non-ASCII character is an emoji or symbol the user
            // typed; keep the distinction so the bar can size it right.
            return text.count == 1 ? .character(text) : .text(text)
        }
    }

    /// A live stand-in so the badge previews unsaved edits.
    private var previewShortcut: CustomShortcut {
        var copy = draft
        copy.chipLabel = resolvedChipLabel
        return copy
    }

    private var canSave: Bool {
        guard !draft.name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard !currentTokens.isEmpty else { return false }
        guard wantsChord || wantsChip else { return false }
        if wantsChord && draft.binding == nil { return false }
        if scopeKind == .process && processMatch.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if scopeKind == .hosts && selectedHosts.isEmpty { return false }
        return true
    }

    private func save() {
        var shortcut = draft
        shortcut.tokens = currentTokens
        shortcut.chipLabel = resolvedChipLabel
        shortcut.binding = wantsChord ? draft.binding : nil
        switch scopeKind {
        case .everywhere: shortcut.scope = .everywhere
        case .hosts:      shortcut.scope = .hosts(Array(selectedHosts))
        case .process:    shortcut.scope = .process(processMatch)
        }
        store.upsert(shortcut)
        syncBarPlacement(for: shortcut)
        dismiss()
    }

    /// "accessory bar chip" is a promise about the bar, so saving has to move
    /// `accessoryBarKeys` with it. Storing the label alone left a chip-only
    /// shortcut unreachable — no chord to press, and nothing ever placed it —
    /// while the editor showed an ON THE BAR preview of a chip that wasn't.
    ///
    /// Placement stays a separate fact from the label: removing a chip from
    /// the preview bar doesn't erase how it renders, and Settings → Keyboard
    /// lists every custom shortcut so it can be put back.
    private func syncBarPlacement(for shortcut: CustomShortcut) {
        appearance.accessoryBarKeys = AccessoryBarPlacement.apply(
            wantsChip: wantsChip,
            chipRawID: shortcut.chipRawID,
            to: appearance.accessoryBarKeys
        )
    }

    // MARK: bits

    @ViewBuilder
    private func typographicPunctuationNote(for text: Binding<String>) -> some View {
        if containsTypographicShortcutPunctuation(text.wrappedValue) {
            VStack(alignment: .leading, spacing: 4) {
                caption("Contains typographic quotes or dashes.")
                Button("Use Straight Quotes") {
                    text.wrappedValue = straightenedShortcutLiteral(text.wrappedValue)
                }
                .font(.body)
                .foregroundStyle(T.fg)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("custom-shortcut-straighten")
            }
        }
    }

    private func fieldLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(T.fgMuted)
    }

    /// Markdown-capable caption. `LocalizedStringKey` both extracts the
    /// literal and keeps the `**bold**` rendering the old `.init(text)` gave.
    private func caption(_ text: LocalizedStringKey) -> Text {
        captionText(Text(text))
    }

    /// The scope picker's caption arrives already resolved from its enum.
    private func caption(resolved text: String) -> Text {
        captionText(Text(verbatim: text))
    }

    private func captionText(_ text: Text) -> Text {
        text
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

func containsTypographicShortcutPunctuation(_ text: String) -> Bool {
    text.contains { "‘’‚‛“”„‟—–".contains($0) }
}

/// Explicit editor action only: saving preserves the field's literal text.
func straightenedShortcutLiteral(_ text: String) -> String {
    text.reduce(into: "") { result, character in
        switch character {
        case "‘", "’", "‚", "‛": result.append("'")
        case "“", "”", "„", "‟": result.append("\"")
        case "—", "–": result.append("--")
        default: result.append(character)
        }
    }
}
