// Tessera/Settings/ExperimentalSettingsView.swift
// Experimental swipe-pad settings: gesture guide, profiles, and voice input.
import SwiftUI
import UIKit

struct ExperimentalSettingsView: View {
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(\.designTokens) private var T

    @Bindable var store: SwipePadProfileStore

    @State private var expandedProfileIDs: Set<UUID> = [SwipePadProfile.builtInClaudeCodeID]
    @State private var editor: MacroEditorDraft?

    var body: some View {
        @Bindable var appearance = appearance

        Form {

            warningRow

            SettingsFormToggle(
                title: "Swipe Pad",
                subtitle: "Floating thumb-zone puck · 3 discrete gestures · radial macros + on-device dictation",
                isOn: $appearance.swipePadEnabled
            )

            SettingsFormField(label: "Gestures") {
                GestureVocabularyCard()
            }

            SettingsFormField(
                label: "Default Corner",
                sub: "The puck remembers its last position per-orientation. This is just the cold-launch fallback."
            ) {
                SegmentedStringPicker(
                    title: "Default Corner",
                    options: [
                        ("topLeft", "Top Left"),
                        ("topRight", "Top Right"),
                        ("bottomLeft", "Bottom Left"),
                        ("bottomRight", "Bottom Right")
                    ],
                    selection: $appearance.swipePadCorner,
                    columns: UIDevice.current.userInterfaceIdiom == .phone ? 2 : nil
                )
            }

            SettingsFormField(label: "Puck Size") {
                SegmentedStringPicker(
                    title: "Puck Size",
                    options: UIDevice.current.userInterfaceIdiom == .phone
                        ? [
                            ("Compact", "Compact · 44pt"),
                            ("standard", "Standard · 52pt")
                        ]
                        : [
                            ("Compact", "Compact · 44pt"),
                            ("standard", "Standard · 52pt"),
                            ("large", "Large · 64pt")
                        ],
                    selection: $appearance.swipePadSize
                )
            }

            SettingsFormField(label: "Profiles · Evaluated Top-to-Bottom · First Match Wins") {
                ProfileListCard(
                    profiles: store.profiles,
                    expandedProfileIDs: $expandedProfileIDs,
                    editor: $editor,
                    onUpdateProfile: store.upsert
                )

                addProfileButton
                    .padding(.top, 14)
            }


            Section("Voice Input") {
                Text("Triggered by double tap on the puck. Independent of the radial — no swipe required.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            SettingsFormToggle(
                title: "On-Device Dictation",
                subtitle: dictationSubtitle,
                isOn: dictationBinding
            )
            .disabled(!isOnDeviceDictationAvailable)

            SettingsFormToggle(
                title: "Commit on Silence",
                subtitle: "Auto-send after 1.2s of silence · otherwise double-tap again to send",
                isOn: $appearance.voiceCommitOnSilence
            )

            SettingsFormToggle(
                title: "Append Return",
                subtitle: "Send a ↵ after the transcript hits the terminal",
                isOn: $appearance.voiceAppendReturn
            )

            SettingsFormToggle(
                title: "Live Waveform on the Puck",
                subtitle: "The puck morphs into a mic+waveform glyph while listening",
                isOn: $appearance.voiceWaveformOnPuck
            )
        }
        .formStyle(.grouped)
        .stackBoundary()
        .sheet(item: $editor) { draft in
            MacroEditorSheet(
                draft: draft,
                onCancel: { editor = nil },
                onSave: { macro in
                    save(macro: macro, for: draft)
                    editor = nil
                }
            )
        }
    }

    private var warningRow: some View {
        Section("Heads Up") {
            Text("Features in this section are under active design — keybindings, defaults, and storage layouts may change between releases.")
                .foregroundStyle(.secondary)
        }
    }

    private var addProfileButton: some View {
        Button {
            let profile = SwipePadProfile(
                id: UUID(),
                name: String(localized: "New Profile"),
                matchProcess: "",
                bindings: [:],
                isBuiltIn: false
            )
            store.upsert(profile)
            expandedProfileIDs.insert(profile.id)
        } label: {
            Label("+ Add Profile", systemImage: "plus")
        }
    }

    private var isOnDeviceDictationAvailable: Bool {
        SpeechDictationController.isOnDeviceAvailable
    }

    private var dictationSubtitle: LocalizedStringKey {
        if isOnDeviceDictationAvailable {
            return "SFSpeechRecognizer · no audio leaves the device · English"
        }
        return "Not available for your language on this device"
    }

    private var dictationBinding: Binding<Bool> {
        // Persisted in AppearancePreferences and consulted by SwipePadView's
        // double-tap handler. Availability only gates the displayed value, so
        // a transient recognizer outage doesn't overwrite the stored choice.
        Binding(
            get: { isOnDeviceDictationAvailable && appearance.voiceDictationEnabled },
            set: { appearance.voiceDictationEnabled = $0 }
        )
    }

    private func save(macro: String, for draft: MacroEditorDraft) {
        guard let idx = store.profiles.firstIndex(where: { $0.id == draft.profileID }) else { return }
        var profile = store.profiles[idx]
        if macro.isEmpty {
            profile.bindings.removeValue(forKey: draft.direction)
        } else {
            profile.bindings[draft.direction] = SwipePadBinding(macro: macro)
        }
        store.upsert(profile)
    }
}

// MARK: - Gesture vocabulary

private struct GestureVocabularyCard: View {
    @Environment(\.designTokens) private var T

    var body: some View {
        Group {
            GestureVocabularyRow(
                glyph: "↗",
                title: "Tap, Hold & Drag",
                subtitle: "Opens the radial · drag to a direction and release to fire that macro · release in the dead-zone to cancel",
                tag: "Macro"
            )
            GestureVocabularyRow(
                glyph: "··",
                title: "Double Tap",
                subtitle: "Starts on-device dictation · puck morphs into a live waveform · tap again or pause to commit",
                tag: "Dictation"
            )
            GestureVocabularyRow(
                glyph: "⊕",
                title: "Long Press",
                subtitle: "Picks up the puck for relocation · drag to any spot and release · snaps to nearest edge",
                tag: "Move"
            )
        }
    }
}

private struct GestureVocabularyRow: View {
    /// The glyph is a typographic mark; the tag names what the gesture does,
    /// so it reads in the reader's language.
    let glyph: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let tag: LocalizedStringKey

    @Environment(\.designTokens) private var T

    var body: some View {
        LabeledContent {
            Text(tag)
        } label: {
            VStack(alignment: .leading) {
                Text(title)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Segmented string picker

private struct SegmentedStringPicker: View {
    let title: LocalizedStringKey
    let options: [(value: String, label: LocalizedStringResource)]
    @Binding var selection: String
    var columns: Int? = nil

    @Environment(\.designTokens) private var T

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.value) { option in
                Text(option.label).tag(option.value)
            }
        }
        .pickerStyle(.menu)
    }
}

// MARK: - Profiles

private struct ProfileListCard: View {
    let profiles: [SwipePadProfile]
    @Binding var expandedProfileIDs: Set<UUID>
    @Binding var editor: MacroEditorDraft?
    let onUpdateProfile: (SwipePadProfile) -> Void

    @Environment(\.designTokens) private var T

    var body: some View {
        ForEach(profiles) { profile in
            ProfileRow(
                profile: profile,
                isExpanded: expandedProfileIDs.contains(profile.id),
                onToggle: { toggle(profile.id) },
                onEdit: { direction in editor = MacroEditorDraft(profile: profile, direction: direction) },
                onUpdate: onUpdateProfile
            )
        }
    }

    private func toggle(_ id: UUID) {
        if expandedProfileIDs.contains(id) {
            expandedProfileIDs.remove(id)
        } else {
            expandedProfileIDs.insert(id)
        }
    }
}

private struct ProfileRow: View {
    let profile: SwipePadProfile
    let isExpanded: Bool
    let onToggle: () -> Void
    let onEdit: (SwipeDirection) -> Void
    let onUpdate: (SwipePadProfile) -> Void

    @Environment(\.designTokens) private var T

    var body: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { isExpanded },
            set: { value in if value != isExpanded { onToggle() } }
        )) {
            if !profile.isBuiltIn { CustomAgentRuleEditor(profile: profile, onUpdate: onUpdate) }
            ForEach(SwipeDirection.allCases, id: \.self) { direction in
                BindingCell(direction: direction, binding: profile.binding(for: direction), onTap: { onEdit(direction) })
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(profile.name)
                Text(verbatim: matchText).font(.footnote).foregroundStyle(.secondary)
                if profile.isBuiltIn {
                    Text(profile.matchProcess.isEmpty ? "Always on" : "Smart Default")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var matchText: String {
        if profile.matchProcess.isEmpty {
            return String(localized: "Catch-all · used whenever no profile above matches the foreground process. All directions unbound by default — bind any to use the puck outside an agent prompt.")
        }
        if profile.matchProcess.hasPrefix("regex:") {
            let pattern = String(profile.matchProcess.dropFirst(6))
            return String(localized: "Match: process matches regex /\(pattern)/")
        }
        return String(localized: "Match: process \(profile.matchProcess)")
    }
}

private struct CustomAgentRuleEditor: View {
    let profile: SwipePadProfile
    let onUpdate: (SwipePadProfile) -> Void

    @Environment(\.designTokens) private var T

    var body: some View {
        Group {
            Text("Profile + Agent Detection")
                .font(.body)
                .foregroundStyle(T.fgMuted)

            profileField("Name", keyPath: \.name)
            profileField("Process or regex:…", keyPath: \.matchProcess)

            Toggle(
                "Detect as an Agent",
                isOn: Binding(
                    get: { profile.agentDetection != nil },
                    set: setAgentDetectionEnabled
                )
            )
            .font(.body)
            .tint(T.accent)

            if let rules = profile.agentDetection {
                ruleField(
                    "Blocking prompt regexes · one per line",
                    value: rules.blockingPromptPatterns.joined(separator: "\n"),
                    update: { text in
                        updateRules { $0.blockingPromptPatterns = splitPatterns(text) }
                    }
                )
                ruleField(
                    "Idle prompt regexes · one per line",
                    value: rules.idlePromptPatterns.joined(separator: "\n"),
                    update: { text in
                        updateRules { $0.idlePromptPatterns = splitPatterns(text) }
                    }
                )
                ruleField(
                    "Menu option regex · captures marker, number, label, shortcut",
                    value: rules.menuOptionPattern,
                    update: { text in updateRules { $0.menuOptionPattern = text } }
                )
                Group {
                    compactRuleField(
                        "Response · {index}/{shortcut}",
                        value: rules.responseTemplate,
                        update: { text in updateRules { $0.responseTemplate = text } }
                    )
                    compactRuleField(
                        "Fallback response",
                        value: rules.fallbackResponseTemplate,
                        update: { text in updateRules { $0.fallbackResponseTemplate = text } }
                    )
                }
                Text("Invalid or incomplete rules degrade to “status unavailable”; Agent Center never guesses controls.")
                    .font(.body)
                    .foregroundStyle(T.fgFaint)
            }
        }

    }

    private func profileField(
        _ placeholder: LocalizedStringKey,
        keyPath: WritableKeyPath<SwipePadProfile, String>
    ) -> some View {
        TextField(
            placeholder,
            text: Binding(
                get: { profile[keyPath: keyPath] },
                set: { value in
                    var updated = profile
                    updated[keyPath: keyPath] = value
                    onUpdate(updated)
                }
            )
        )
        .agentRuleFieldStyle(tokens: T, mono: keyPath != \.name)
    }

    private func ruleField(
        _ placeholder: LocalizedStringKey,
        value: String,
        update: @escaping (String) -> Void
    ) -> some View {
        TextField(placeholder, text: Binding(get: { value }, set: update), axis: .vertical)
            .lineLimit(2...4)
            .agentRuleFieldStyle(tokens: T)
    }

    private func compactRuleField(
        _ placeholder: LocalizedStringKey,
        value: String,
        update: @escaping (String) -> Void
    ) -> some View {
        TextField(placeholder, text: Binding(get: { value }, set: update))
            .agentRuleFieldStyle(tokens: T)
    }

    private func setAgentDetectionEnabled(_ enabled: Bool) {
        var updated = profile
        updated.agentDetection = enabled ? AgentDetectionRules(
            blockingPromptPatterns: [],
            idlePromptPatterns: [],
            responseTemplate: "{index}"
        ) : nil
        onUpdate(updated)
    }

    private func updateRules(_ mutate: (inout AgentDetectionRules) -> Void) {
        guard var rules = profile.agentDetection else { return }
        mutate(&rules)
        var updated = profile
        updated.agentDetection = rules
        onUpdate(updated)
    }

    private func splitPatterns(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

private extension View {
    func agentRuleFieldStyle(tokens: DesignTokens, mono: Bool = true) -> some View {
        self
            .font(mono ? .system(.body, design: .monospaced) : .body)
            .literalTextInput()

    }
}

private struct BindingCell: View {
    let direction: SwipeDirection
    let binding: SwipePadBinding
    let onTap: () -> Void

    @Environment(\.designTokens) private var T

    var body: some View {
        Button(action: onTap) {
            LabeledContent {
                Text(verbatim: binding.isBound ? binding.macro : "+ add")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            } label: {
                VStack(alignment: .leading) {
                    Text(verbatim: direction.arrow + " " + (binding.isBound ? direction.roleName : String(localized: "Not bound")))
                    Text(binding.isBound
                         ? String(localized: "Drag \(direction.rawValue)")
                         : String(localized: "Drag \(direction.rawValue) · petal hidden until set"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
    }

    private var directionColor: Color {
        switch direction {
        case .left:  return T.red
        case .right: return T.green
        case .up:    return T.amber
        case .down:  return T.accent
        }
    }
}

private extension SwipeDirection {
    var arrow: String {
        switch self {
        case .left:  return "←"
        case .right: return "→"
        case .up:    return "↑"
        case .down:  return "↓"
        }
    }

    var roleName: String {
        switch self {
        case .left:  return String(localized: "Deny")
        case .right: return String(localized: "Approve")
        case .up:    return String(localized: "Always Allow")
        case .down:  return String(localized: "Custom Macro")
        }
    }
}

// MARK: - Macro editor

private struct MacroEditorDraft: Identifiable {
    let profileID: UUID
    let profileName: String
    let direction: SwipeDirection
    let macro: String

    init(profile: SwipePadProfile, direction: SwipeDirection) {
        self.profileID = profile.id
        self.profileName = profile.name
        self.direction = direction
        self.macro = profile.binding(for: direction).macro
    }

    var id: String { "\(profileID.uuidString)-\(direction.rawValue)" }
}

private struct MacroEditorSheet: View {
    let draft: MacroEditorDraft
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @Environment(\.designTokens) private var T
    @State private var macro: String

    init(
        draft: MacroEditorDraft,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self.draft = draft
        self.onCancel = onCancel
        self.onSave = onSave
        self._macro = State(initialValue: draft.macro)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // Single line: Return must not put a raw newline in the macro
                    // (↵ in the spec is how a macro sends Enter).
                    TextField("Macro Spec", text: $macro)
                        .font(.system(.body, design: .monospaced))
                        .literalTextInput()
                } header: {
                    Text("\(draft.profileName) · drag \(draft.direction.rawValue)")
                } footer: {
                    Text("Macro spec: literal chars, ↵ for Enter, esc/\\e/\\x1b for Escape, \\t/tab, \\r, \\n.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Macro").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(macro) }.modifier(NativeButtonStyle(prominent: true))
                }
            }.stackBoundary()
        }
    }
}
