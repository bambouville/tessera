import SwiftUI
import SwiftData
import TmuxControl
import PortForwarding
import UIKit

private enum Tab: String, CaseIterable {
    case connection
    case advanced
    case forwarding
    case snippets

    /// The raw value stays the stable identity; the tab strip shows this.
    var displayName: LocalizedStringResource {
        switch self {
        case .connection: return LocalizedStringResource(
            "Connection", comment: "Host editor tab")
        case .advanced:   return LocalizedStringResource(
            "Advanced", comment: "Host editor tab")
        case .forwarding: return LocalizedStringResource(
            "Forwarding", comment: "Host editor tab: port forwarding")
        case .snippets:   return LocalizedStringResource(
            "Snippets", comment: "Host editor tab: startup command snippets")
        }
    }
}

struct HostEditorCredentialDraft: Equatable {
    private(set) var hostID: UUID?
    var password = ""
    var jumpPasswords: [UUID: String] = [:]

    mutating func beginEditing(hostID: UUID) {
        guard self.hostID != hostID else { return }
        self.hostID = hostID
        password = ""
        jumpPasswords = [:]
    }
}

/// Keychain writes precede the checked SwiftData save. Undo them if either store fails.
struct HostEditorCredentialChanges {
    private let keychain: KeychainClient
    private var passwords: [(id: UUID, previous: String?)] = []
    private var identities: [(host: PersistedHost, previous: Identity?, identity: Identity)] = []

    init(keychain: KeychainClient = .live) { self.keychain = keychain }

    mutating func passwordIdentity(for host: PersistedHost, name: String, in context: ModelContext) -> Identity {
        if let existing = host.identity, case .password = existing.credentialMode { return existing }
        let identity = Identity(name: name, user: host.user, credentialMode: .password)
        assignNew(identity, to: host, in: context)
        ContinuationDraftRecoveryStore().registerCreatedIdentity(identity.id)
        return identity
    }

    mutating func selectKey(_ keyID: UUID, name: String, for host: PersistedHost, in context: ModelContext) throws {
        // Key identities are shared across hosts. Only a row created by this edit is ours to undo.
        if let existing = try context.fetch(FetchDescriptor<Identity>()).first(where: { $0.credentialMode == .key(keyID) }) {
            host.identity = existing
        } else {
            assignNew(Identity(name: name, credentialMode: .key(keyID)), to: host, in: context)
        }
    }

    private mutating func assignNew(_ identity: Identity, to host: PersistedHost, in context: ModelContext) {
        identities.append((host, host.identity, identity))
        context.insert(identity)
        host.identity = identity
    }

    mutating func setPassword(_ value: String, for id: UUID) throws {
        let previous = try KeychainHelper.password(forIdentityID: id, keychain: keychain)
        if let previous, previous.utf8.elementsEqual(value.utf8) { return }
        try KeychainHelper.setPassword(value, forIdentityID: id, keychain: keychain)
        passwords.append((id, previous))
    }

    func rollBack(in context: ModelContext) throws {
        var failure: Error?
        for (id, previous) in passwords.reversed() {
            do {
                if let previous {
                    try KeychainHelper.setPassword(previous, forIdentityID: id, keychain: keychain)
                } else {
                    try KeychainHelper.deletePassword(forIdentityID: id, keychain: keychain)
                }
            } catch { failure = error }
        }
        for (host, previous, identity) in identities.reversed() {
            if host.identity === identity { host.identity = previous }
            context.delete(identity)
        }
        if let failure { throw failure }
    }
}

/// Edit form for a single saved host. Replaces the old HostEntryView
/// with SwiftData binding and identity selection.
struct HostDetailView: View {
    @Bindable var host: PersistedHost
    @Environment(\.modelContext) private var modelContext
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(AppearancePreferences.self) private var appearance
    @Environment(HostTerminalBackgroundStore.self) private var hostBackgrounds
    @Environment(TunnelsRegistry.self) private var tunnelsRegistry
    /// Optional so a view mounted outside `RootView` (previews, harnesses) falls
    /// back to the shipped chord instead of trapping on a missing store.
    @Environment(ShortcutStore.self) private var shortcutStore: ShortcutStore?
    @Query(sort: \StoredKey.createdAt, order: .reverse) private var storedKeys: [StoredKey]
    var onConnect: (PersistedHost, String, [UUID: String]) -> Void
    var onCancel: () -> Void
    var onSave: (() -> Void)? = nil
    var onDelete: () -> Void
    var continuationSourceLabel: String? = nil
    var continuationAction: ContinuationAction? = nil
    var continuationTmuxSessionName: String? = nil
    var compactPrimaryTitle: LocalizedStringKey = "Save"
    var onAuthorizeFromPeer: (() -> Void)? = nil

    /// Transient password — entered here and never stored in SwiftData.
    /// Continuation drafts persist it only through the existing
    /// ThisDeviceOnly Keychain boundary before connecting.
    @State private var credentials = HostEditorCredentialDraft()
    @State private var selectedTab: Tab = .connection
    @State private var newTag: String = ""
    /// Mirrors `HostOSDetectionState.isManuallySet(hostID:)`, kept in
    /// `@State` so toggling between auto/manual triggers a SwiftUI
    /// re-render that hides or shows the OS picker.
    @State private var isOSManual: Bool = false
    /// Mirrors this host's `HostJumpLink.jumpHostID`, kept in `@State`
    /// so picking a bastion re-renders the path caption immediately.
    @State private var jumpHostID: UUID?
    /// Per-hop passwords are session-scoped like the destination password.
    /// They are never persisted; the resulting Host DTO retains them for
    /// reconnecting Mosh/tmux/File side channels during this live session.
    // Keep the cross-shell fields in one staged draft. A single state owner
    // survives compact/regular transitions, and Cancel has the same semantics
    // on both layouts instead of SwiftData autosaving only the regular form.
    @State private var compactName = ""
    @State private var compactAddress = ""
    @State private var compactPort = 22
    @State private var compactUser = ""
    @State private var compactIdentityKeyID: UUID?
    @State private var compactIdentityWasChanged = false
    @State private var compactTransport: HostTransport = .ssh
    @State private var compactAgentForwarding = HostAgentForwardingDraft()
    @State private var compactPortForwardRules: [PortForwardRule] = []
    @State private var compactDraftLoaded = false
    @State private var editorError: String?

    private let osHintOptions = ["macos", "ubuntu", "debian", "alpine", "linux", "raspbian"]

    private var isPhone: Bool {
        CompactLayout.isPhone(horizontalSizeClass)
    }

    /// A host counts as a draft (just-created via ⌘N / sidebar +) when
    /// both name and address are still empty. Drafts get the "new host"
    /// title and no delete button; cancel deletes the empty record so
    /// it doesn't litter the host list.
    private var isDraft: Bool {
        host.name.trimmingCharacters(in: .whitespaces).isEmpty
            && host.address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var isContinuationDraft: Bool {
        continuationSourceLabel != nil
    }

    var body: some View {
        ZStack {
            T.presentationBg.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                PageHeader(
                    title: isContinuationDraft
                        ? String(localized: "Add Host & Connect")
                        : (isDraft
                            ? String(localized: "New Host")
                            : (host.name.isEmpty ? String(localized: "Host") : host.name)),
                    onCancel: onCancel,
                    onDelete: (isDraft || isContinuationDraft) ? nil : onDelete
                )
                if let continuationSourceLabel {
                    HStack(spacing: 7) {
                        Image(systemName: "rectangle.on.rectangle.angled")
                        Text("From \(continuationSourceLabel)")
                    }
                    .font(Typography.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(T.accent)
                    .padding(.horizontal, isPhone ? 18 : 40)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(T.accentSoft)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(T.border).frame(height: 0.5)
                    }
                }
                if !isPhone {
                    SegmentedTabBar(selectedTab: $selectedTab)
                } else if !isContinuationDraft {
                    CompactHostSectionPicker(selectedTab: $selectedTab)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if continuationSourceLabel != nil {
                            Label(
                                "Sent as a secret-free descriptor. No password, private key, or trust pin was included; authentication happens on this device.",
                                systemImage: "lock.shield"
                            )
                            .font(Typography.ui(size: 10.5))
                            .foregroundStyle(T.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(T.inputBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(T.border, lineWidth: 1)
                            }
                        }

                        tabContent
                    }
                        .padding(.horizontal, isPhone ? 18 : 40)
                        .padding(.top, isPhone ? 20 : 28)
                        .padding(.bottom, 24)
                        .frame(maxWidth: 560, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if let editorError {
                    Text(verbatim: editorError)
                        .font(Typography.ui(size: 11))
                        .foregroundStyle(T.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal)
                }
                if isPhone {
                    compactEditorBar
                } else {
                    connectBar
                }
            }
            .background(T.presentationBg)
        }
        .task(id: host.id) {
            // Secrets are scoped to one explicit host edit. Structural view
            // reuse must never make one host's password observable or usable
            // by the next host.
            credentials.beginEditing(hostID: host.id)
            editorError = nil
            compactDraftLoaded = false
            isOSManual = HostOSDetectionState.isManuallySet(hostID: host.id)
            jumpHostID = HostJumpChainResolver.link(for: host.id, in: modelContext)?.jumpHostID
            loadCompactDraftIfNeeded()
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        // The continuation handoff renders no section picker — it is a focused
        // one-shot form, not the editor — so it stays on the connection fields
        // whatever `selectedTab` happens to hold. Every other path, phone and
        // iPad alike, walks the same four sections.
        if isPhone && isContinuationDraft {
            connectionTab
        } else {
            switch selectedTab {
            case .connection:
                connectionTab
            case .advanced:
                advancedTab
            case .forwarding:
                forwardingTab
            case .snippets:
                snippetsTab
            }
        }
    }

    private var connectBar: some View {
        Btn(style: .primary, full: true, action: {
            connectFromEditor()
        }) {
            HStack {
                Text("Connect")
                    .font(Typography.ui(size: 13, weight: .semibold))
                Spacer()
                Image(systemName: "arrow.right")
            }
        }
        .disabled(!connectEnabled)
        .opacity(connectEnabled ? 1 : 0.5)
        // From the keymap, not a literal: the terminal container has no selector
        // for `.connect`, so this button is the whole registration — a literal
        // here makes the editor's connect row inert.
        .storedKeyboardShortcut(.connect, in: shortcutStore)
        .padding(.horizontal, isPhone ? 18 : 36)
        .padding(.vertical, 16)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity)
        .background(T.presentationBg)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(T.border)
                .frame(height: 0.5)
        }
    }

    private var compactEditorBar: some View {
        HStack(spacing: 10) {
            Btn("Cancel", full: true, action: onCancel)
            Btn(compactPrimaryTitle, style: .primary, full: true, action: saveCompactDraft)
                .disabled(!compactSaveEnabled)
                .opacity(
                    compactSaveEnabled ? 1 : 0.5
                )
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(T.presentationBg)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(T.border)
                .frame(height: 0.5)
        }
    }

    private var connectEnabled: Bool {
        !compactAddress.trimmingCharacters(in: .whitespaces).isEmpty
            && (!destinationNeedsCredentialInput || !credentials.password.isEmpty)
            && passwordJumpHosts.allSatisfy { !jumpPasswordRequired(for: $0) }
    }

    private var compactSaveEnabled: Bool {
        !compactAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!isContinuationDraft
                || !destinationNeedsCredentialInput
                || !credentials.password.isEmpty)
            && passwordJumpHosts.allSatisfy { !jumpPasswordRequired(for: $0) }
    }

    // MARK: - Tabs

    private var connectionTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            Field(label: "Name") {
                Input(text: hostNameBinding, verbatimPlaceholder: "my-server")
                    .literalTextInput()
            }

            if isPhone {
                HStack(alignment: .top, spacing: 12) {
                    addressField
                    portField
                        .frame(width: 86)
                }
            } else {
                addressField

                HStack(spacing: 16) {
                    portField
                        .frame(width: 120)
                    Spacer()
                }
            }

            if isPhone {
                HStack(alignment: .top, spacing: 12) {
                    userField
                    identityField
                }
            } else {
                userField
                identityField
            }

            if showsPasswordField {
                Field(label: "Password") {
                    VStack(alignment: .leading, spacing: 6) {
                        Input(text: $credentials.password, verbatimPlaceholder: "••••••••", secure: true)
                            .textContentType(.password)

                        if isPhone {
                            Text("Saving replaces the password stored in this device's keychain.")
                                .font(Typography.ui(size: 11))
                                .foregroundStyle(T.fgDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if destinationNeedsCredentialInput {
                CredentialCardView(
                    password: $credentials.password,
                    hostName: hostNameBinding.wrappedValue,
                    onAuthorizeFromPeer: preparedPeerAuthorizationAction
                )
            }

            transportSection

            if isPhone && isContinuationDraft {
                // Handoff form: a read-only route summary plus whatever hop
                // passwords the secret-free descriptor could not carry.
                compactContinuationRouteSummary
                if isCredentialSetupContext {
                    compactContinuationJumpCredentials
                }
            } else {
                // `jumpHostSection` already carries the hop-password inputs and
                // the chain caption, so the compact editor must not also render
                // `compactContinuationJumpCredentials` — they would double up.
                jumpHostSection
                launchSection
            }
        }
    }

    @ViewBuilder
    private var compactContinuationRouteSummary: some View {
        if let continuationAction {
            Field(label: "Handoff Action") {
                VStack(alignment: .leading, spacing: 5) {
                    Text(
                        continuationAction == .continueSession
                            ? "Continue tmux Session"
                            : "Reconnect with a New Shell"
                    )
                    .font(Typography.ui(size: 12.5, weight: .medium))
                    .foregroundStyle(T.fg)

                    if continuationAction == .continueSession,
                       let sessionName = continuationTmuxSessionName,
                       !sessionName.isEmpty {
                        Text(sessionName)
                            .font(Typography.ui(size: 11.5))
                            .foregroundStyle(T.accent)
                    }

                    Text(
                        continuationAction == .continueSession
                            ? "The same server-side screen remains attached on both devices."
                            : "Plain SSH and Mosh open a new remote shell on this device."
                    )
                    .font(Typography.ui(size: 10))
                    .foregroundStyle(T.fgDim)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(T.border, lineWidth: 1)
                }
            }
        }
    }

    private var advancedTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            Field(label: "OS Logo") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        osModeButton(manual: false, label: "Auto")
                        osModeButton(manual: true,  label: "Manual")
                    }
                    .animation(.easeInOut(duration: 0.15), value: isOSManual)

                    if isOSManual {
                        // Manual override — pick any OS from the list.
                        // Setter is straight assignment; the manual flag
                        // is already on, so the next probe writeback will
                        // be ignored.
                        Menu {
                            ForEach(osHintOptions, id: \.self) { option in
                                Button(option) { host.osHint = option }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(host.osHint)
                                    .font(Typography.ui(size: 13))
                                    .foregroundStyle(T.fg)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(Typography.ui(size: 11))
                                    .foregroundStyle(T.fgDim)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(T.inputBg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(T.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("Auto-detected on connect (currently: \(host.osHint))")
                            .font(Typography.ui(size: 11))
                            .foregroundStyle(T.fgDim)
                    }
                }
            }

            terminalBackgroundField

            Field(label: "Tags") {
                VStack(alignment: .leading, spacing: 10) {
                    if !host.tags.isEmpty {
                        tagPills
                    }

                    HStack(spacing: 8) {
                        Input(text: $newTag, placeholder: "Tag")
                            .literalTextInput()
                            .onSubmit(addTag)

                        Btn("Add", style: .default, compact: true, action: addTag)
                            .disabled(trimmedNewTag.isEmpty)
                            .opacity(trimmedNewTag.isEmpty ? 0.5 : 1)
                    }
                }
            }

            Field(label: "Notes", sub: "Free-form notes stored with this host") {
                multilineInput("Notes", text: $host.notes)
            }

            Field(label: "Environment Variables", sub: "One KEY=value per line; an optional leading `export ` is stripped. Values are passed to the remote shell verbatim — `$HOME`, `$(…)`, and quotes work as written.") {
                multilineInput(verbatim: "PATH=/opt/local/bin:$PATH\nEDITOR=nvim", text: $host.envVars)
                    .literalTextInput()
            }

            Text("tmux gotcha: env vars and the startup snippet only run when tmux *starts*. If you re-attach to an existing tmux session on this host, the running panes keep their old env. Run `tmux kill-server` on the remote (or kill the session) and reconnect to pick up changes.")
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgDim)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, -8)
        }
    }

    private var forwardingTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            ToggleRow(
                title: "Forward SSH Agent",
                subtitle: "Every signature requires biometrics or passcode on this device.",
                isOn: Binding(get: { compactAgentForwarding.enabled }, set: { compactAgentForwarding.edit($0) })
            )
            .disabled(compactTransport != .ssh)
            if compactTransport != .ssh {
                Text("Agent forwarding is unavailable after the Mosh SSH bootstrap.")
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForwardingTabView(
                host: host,
                stagedRules: $compactPortForwardRules,
                transportOverride: compactTransport
            )
        }
    }

    // MARK: - Terminal background override

    private var backgroundOverride: HostTerminalBackgroundOverride {
        hostBackgrounds.override(for: host.id)
    }

    private var selectedTheme: TerminalTheme {
        TerminalTheme.find(id: appearance.terminalThemeID)
    }

    private var globalBackgroundCaption: String {
        if let bg = appearance.globalTerminalBackground {
            return String(localized: "Follows Settings → Themes (currently: custom image · dim \(Int((bg.dim * 100).rounded()))%).")
        }
        return String(localized: "Follows Settings → Themes (currently: theme color).")
    }

    private var terminalBackgroundField: some View {
        Field(label: "Terminal Background") {
            VStack(alignment: .leading, spacing: 10) {
                segmentedRow {
                    backgroundModeButton(.inherit, label: "Global")
                    backgroundModeButton(.color, label: "Theme Color")
                    backgroundModeButton(.image, label: "Image")
                }
                .animation(.easeInOut(duration: 0.15), value: backgroundOverride.mode)

                switch backgroundOverride.mode {
                case .inherit:
                    Text(verbatim: globalBackgroundCaption)
                        .font(Typography.ui(size: 11))
                        .foregroundStyle(T.fgDim)
                        .fixedSize(horizontal: false, vertical: true)
                case .color:
                    Text("Always the theme's solid color on this host, even when a global picture is set.")
                        .font(Typography.ui(size: 11))
                        .foregroundStyle(T.fgDim)
                        .fixedSize(horizontal: false, vertical: true)
                case .image:
                    TerminalBackgroundImageControls(
                        imageID: backgroundOverride.imageID,
                        dim: backgroundOverride.dim,
                        blur: backgroundOverride.blur,
                        fillMode: backgroundOverride.fillMode,
                        theme: selectedTheme,
                        onImport: { data in
                            guard let imported = TerminalBackgroundImageStore.importImage(data: data) else {
                                NSLog("[TerminalBackground] host import failed host=%@", host.id.uuidString)
                                return
                            }
                            // set(_:for:) deletes the previously stored file
                            // when the id changes.
                            var override = backgroundOverride
                            override.imageID = imported.id
                            hostBackgrounds.set(override, for: host.id)
                        },
                        onRemove: {
                            var override = backgroundOverride
                            override.imageID = nil
                            hostBackgrounds.set(override, for: host.id)
                        },
                        onDimChanged: { dim in
                            var override = backgroundOverride
                            override.dim = dim
                            hostBackgrounds.set(override, for: host.id)
                        },
                        onBlurChanged: { blur in
                            var override = backgroundOverride
                            override.blur = blur
                            hostBackgrounds.set(override, for: host.id)
                        },
                        onFillModeChanged: { mode in
                            var override = backgroundOverride
                            override.fillMode = mode
                            hostBackgrounds.set(override, for: host.id)
                        }
                    )
                }
            }
        }
    }

    private func backgroundModeButton(
        _ mode: HostTerminalBackgroundMode,
        label: LocalizedStringKey
    ) -> some View {
        let isSelected = backgroundOverride.mode == mode
        // Equal-width on iPad; natural width on the phone so `segmentedRow`'s
        // flow layout can wrap the row instead of squeezing "theme color".
        return Btn(style: isSelected ? .primary : .default, full: !isPhone, action: {
            var override = backgroundOverride
            override.mode = mode
            hostBackgrounds.set(override, for: host.id)
        }) {
            Text(label)
                .font(Typography.ui(size: 13, weight: isSelected ? .semibold : .regular))
        }
    }

    private var snippetsTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            Field(label: "Startup Snippet", sub: "Commands run immediately after connect") {
                multilineInput("Startup Snippet", text: $host.startupSnippet, mono: true)
                    .literalTextInput()
            }
        }
    }

    // MARK: - User + identity rows

    private var addressField: some View {
        Field(label: "Address") {
            Input(text: hostAddressBinding, verbatimPlaceholder: "192.168.1.10", mono: true)
                .literalTextInput()
                .textContentType(.URL)
        }
    }

    private var userField: some View {
        Field(label: "User") {
            Input(text: hostUserBinding, placeholder: "Username", mono: true)
                .literalTextInput()
                .textContentType(.username)
        }
    }

    /// Inline native Picker (matches the os-hint Picker styling). Lists
    /// every `StoredKey` so the user can pick a key directly without
    /// having to manage `Identity` entities by hand. Selection writes
    /// through to `host.identity`, find-or-creating an Identity that
    /// wraps the chosen key.
    private var identityField: some View {
        Field(label: "Identity") {
            Menu {
                Button("None") { identityKeyBinding.wrappedValue = nil }
                ForEach(storedKeys) { key in
                    Button(key.name) { identityKeyBinding.wrappedValue = key.id }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: identityDisplayLabel)
                        .font(Typography.ui(size: 13))
                        .foregroundStyle(T.fg)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(Typography.ui(size: 11))
                        .foregroundStyle(T.fgDim)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(T.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var identityDisplayLabel: String {
        if !compactIdentityWasChanged,
           compactIdentityKeyID == nil,
           let identity = host.identity {
            if !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return identity.name
            }
            switch identity.credentialMode {
            case .password:
                return String(localized: "Password")
            case .legacyDevKey:
                return String(localized: "Legacy key")
            case .none:
                return String(localized: "None")
            case .key:
                break
            }
        }
        let noKey = String(localized: "None")
        guard let id = identityKeyBinding.wrappedValue else { return noKey }
        return storedKeys.first(where: { $0.id == id })?.name ?? noKey
    }

    private var identityKeyBinding: Binding<UUID?> {
        Binding(
            get: { compactIdentityKeyID },
            set: { newKeyID in
                compactIdentityKeyID = newKeyID
                compactIdentityWasChanged = true
            }
        )
    }

    private var tagPills: some View {
        FlowLayout(spacing: 6) {
            ForEach(Array(host.tags.enumerated()), id: \.offset) { index, tag in
                Button {
                    removeTag(at: index)
                } label: {
                    HStack(spacing: 4) {
                        Text(tag)
                        Text(verbatim: "✕")
                    }
                    .font(Typography.ui(size: 10))
                    .foregroundStyle(T.fgMuted)
                    .padding(.vertical, 2)
                    .padding(.horizontal, 7)
                    .background(T.isLight ? Color.black.opacity(0.04) : Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(T.border, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var trimmedNewTag: String {
        newTag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func addTag() {
        let tag = trimmedNewTag
        guard !tag.isEmpty else { return }
        guard !host.tags.contains(tag) else {
            newTag = ""
            return
        }

        host.tags.append(tag)
        newTag = ""
    }

    private func removeTag(at index: Int) {
        guard host.tags.indices.contains(index) else { return }
        host.tags.remove(at: index)
    }

    /// Prose shown until the field is filled in — extracted and translated.
    private func multilineInput(_ placeholder: LocalizedStringKey, text: Binding<String>, mono: Bool = false) -> some View {
        multilineInput(placeholder: Text(placeholder), text: text, mono: mono)
    }

    /// Sample input that must read the same in every language: shell syntax,
    /// paths, `KEY=value` pairs.
    private func multilineInput(verbatim placeholder: String, text: Binding<String>) -> some View {
        multilineInput(placeholder: Text(verbatim: placeholder), text: text, mono: true)
    }

    private func multilineInput(placeholder: Text, text: Binding<String>, mono: Bool) -> some View {
        TextField(text: text, prompt: placeholder, axis: .vertical) { placeholder }
            .lineLimit(4...10)
            .font(mono ? Typography.code(size: 13) : Typography.ui(size: 13))
            .foregroundStyle(T.fg)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(T.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(T.border, lineWidth: 1)
            )
    }

    // MARK: - Launch mode section (R6.7 + R6.8)

    private var transportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Transport")
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgMuted)

            HStack(spacing: 8) {
                transportButton(.ssh, label: "ssh")
                transportButton(.mosh, label: "mosh")
            }
            .animation(.easeInOut(duration: 0.15), value: selectedTransport)

            Text(selectedTransport.editorDescription)
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgDim)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Jump host

    private var eligibleJumpHosts: [PersistedHost] {
        HostJumpChainResolver.eligibleJumpHosts(for: host.id, in: modelContext)
            .sorted {
                jumpHostDisplayName($0).localizedCaseInsensitiveCompare(
                    jumpHostDisplayName($1)
                ) == .orderedAscending
            }
    }

    private func jumpHostDisplayName(_ host: PersistedHost) -> String {
        host.name.isEmpty ? host.address : host.name
    }

    private var selectedJumpHostLabel: String {
        guard let jumpHostID else { return String(localized: "None") }
        let descriptor = FetchDescriptor<PersistedHost>(
            predicate: #Predicate { $0.id == jumpHostID }
        )
        guard let bastion = (try? modelContext.fetch(descriptor))?.first else {
            return String(localized: "Missing host")
        }
        return jumpHostDisplayName(bastion)
    }

    /// Resolved multi-hop path (or the broken-chain warning) for the
    /// caption under the picker.
    private var jumpChainCaption: String? {
        guard jumpHostID != nil else { return nil }
        let resolution = HostJumpChainResolver.resolve(for: host, in: modelContext)
        if resolution.isBroken {
            let reason = resolution.brokenReason
                ?? String(localized: "The jump chain could not be resolved.")
            return String(localized: "⚠ \(reason) connections fail until this is fixed.")
        }
        let path = (resolution.hops.map(jumpHostDisplayName)
                    + [jumpHostDisplayName(host)]).joined(separator: " → ")
        // Both path forms are whole sentences: the parenthetical is a clause,
        // not a suffix that can be appended in every language.
        var caption = resolution.hops.count > 1
            ? String(localized: "Path: \(path) (the jump host's own jump host extends the chain)")
            : String(localized: "Path: \(path)")
        if host.transport == .mosh {
            caption += "\n" + String(localized: "Mosh UDP cannot traverse bastions — if the Mosh server is unreachable the session falls back to SSH.")
        }
        return caption
    }

    private func setJumpHost(_ id: UUID?) {
        HostJumpChainResolver.setJumpHost(id, for: host.id, in: modelContext)
        try? modelContext.save()
        jumpHostID = id
    }

    private var passwordJumpHosts: [PersistedHost] {
        let resolution = HostJumpChainResolver.resolve(for: host, in: modelContext)
        guard !resolution.isBroken else { return [] }
        return resolution.hops.filter {
            switch $0.identity?.credentialMode {
            case .some(.password):
                return true
            case nil, .some(.none):
                // A secret-free continuation cannot classify a fresh hop's
                // credential. Offer an explicit transient password field; a
                // configured key/legacy-key identity remains authoritative and
                // must never be weakened into a password fallback.
                return isCredentialSetupContext
            case .some(.key), .some(.legacyDevKey):
                return false
            }
        }
    }

    private func jumpPasswordRequired(for jumpHost: PersistedHost) -> Bool {
        if hasStoredJumpPassword(for: jumpHost) { return false }
        return (credentials.jumpPasswords[jumpHost.id] ?? "").isEmpty
    }

    private func hasStoredJumpPassword(for jumpHost: PersistedHost) -> Bool {
        guard let identity = jumpHost.identity,
              case .password = identity.credentialMode,
              let stored = try? KeychainHelper.password(forIdentityID: identity.id) else {
            return false
        }
        return !stored.isEmpty
    }

    private var jumpHostsNeedingPasswordInput: [PersistedHost] {
        passwordJumpHosts.filter { !hasStoredJumpPassword(for: $0) }
    }

    private func jumpPasswordBinding(for hostID: UUID) -> Binding<String> {
        Binding(
            get: { credentials.jumpPasswords[hostID] ?? "" },
            set: { credentials.jumpPasswords[hostID] = $0 }
        )
    }

    @ViewBuilder
    private var jumpPasswordInputs: some View {
        ForEach(jumpHostsNeedingPasswordInput, id: \.id) { jumpHost in
            Field(label: "Password · \(jumpHostDisplayName(jumpHost))") {
                Input(
                    text: jumpPasswordBinding(for: jumpHost.id),
                    verbatimPlaceholder: "••••••••",
                    secure: true
                )
                .textContentType(.password)
            }
        }

        if !jumpHostsNeedingPasswordInput.isEmpty {
            Text(isContinuationDraft
                 ? "Stored only in this device's keychain — never synced"
                 : "Jump-host passwords are kept only for this live session.")
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgDim)
        }
    }

    private var compactContinuationJumpCredentials: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !jumpHostsNeedingPasswordInput.isEmpty {
                Text("Jump-Host Authentication")
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgMuted)
                jumpPasswordInputs
            }

            if let jumpChainCaption {
                Text(verbatim: jumpChainCaption)
                    .font(Typography.ui(size: 10))
                    .foregroundStyle(T.fgDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var jumpHostSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Jump Host")
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgMuted)

            Menu {
                Button("None") { setJumpHost(nil) }
                ForEach(eligibleJumpHosts, id: \.id) { candidate in
                    Button(jumpHostDisplayName(candidate)) {
                        setJumpHost(candidate.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: selectedJumpHostLabel)
                        .font(Typography.ui(size: 13))
                        .foregroundStyle(T.fg)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(Typography.ui(size: 11))
                        .foregroundStyle(T.fgDim)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(T.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            jumpPasswordInputs

            if let jumpChainCaption {
                Text(verbatim: jumpChainCaption)
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Connect through another saved host (SSH bastion / ProxyJump).")
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    /// Single segmented picker + one conditional field. The three modes
    /// are mutually exclusive by design — users pick exactly one of
    /// auto-tmux (default name), pinned-tmux (user-specified name), or
    /// custom command (replaces auto-tmux entirely).
    private var launchSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Launch")
                .font(Typography.ui(size: 11))
                .foregroundStyle(T.fgMuted)

            // Custom 3-way segmented control. SwiftUI's .segmented
            // picker renders unselected labels as low-contrast gray
            // which is invisible on the black background — so we
            // roll our own using the same styling vocabulary as the
            // rest of the form (white opacity-0.08 field background
            // for unselected, solid white for selected).
            segmentedRow {
                modeButton(.autoTmux, label: "Auto-tmux")
                modeButton(.pinnedTmux, label: "Named tmux")
                modeButton(.customCommand, label: "Custom")
            }
            .animation(.easeInOut(duration: 0.15), value: host.launchMode)

            switch host.launchMode {
            case .autoTmux:
                Text(verbatim: autoTmuxDescription)
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
            case .pinnedTmux:
                Field(label: "tmux Session Name") {
                    Input(
                        text: optionalStringBinding($host.tmuxSessionName),
                        verbatimPlaceholder: "dev"
                    )
                    .literalTextInput()
                }

                Text("Letters, numbers, dash, underscore, dot only; anything else falls back to the auto-derived name.")
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
            case .customCommand:
                Field(label: "Launch Command") {
                    Input(
                        text: optionalStringBinding($host.launchCommand),
                        verbatimPlaceholder: customLaunchPlaceholder,
                        mono: true
                    )
                    .literalTextInput()
                }

                Text(customLaunchDescription)
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
            }
        }
        .padding(.vertical, 4)
    }

    private func transportButton(_ transport: HostTransport, label: String) -> some View {
        let isSelected = selectedTransport == transport
        return Btn(style: isSelected ? .primary : .default, full: true, action: {
            compactTransport = transport
        }) {
            Text(verbatim: label)
                .font(Typography.ui(size: 13, weight: isSelected ? .semibold : .regular))
        }
    }

    /// Three-way selectors keep the iPad's equal-width segmented row. The same
    /// row on a 390pt phone is three ~112pt cells inside the 18pt page margins
    /// — narrower than "theme color" renders at 13pt mono, and Dynamic Type
    /// only widens the labels — so on compact the buttons size to their own
    /// text and wrap onto a second line rather than clipping or squeezing.
    /// Two-button rows (transport, os logo) keep ~173pt cells and stay put.
    @ViewBuilder
    private func segmentedRow<Content: View>(
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        if isPhone {
            FlowLayout(spacing: 8) { content() }
        } else {
            HStack(spacing: 8) { content() }
        }
    }

    private func modeButton(_ mode: HostLaunchMode, label: LocalizedStringKey) -> some View {
        let isSelected = host.launchMode == mode
        // Equal-width on iPad, natural width inside the compact flow row.
        return Btn(style: isSelected ? .primary : .default, full: !isPhone, action: { host.launchMode = mode }) {
            Text(label)
                .font(Typography.ui(size: 13, weight: isSelected ? .semibold : .regular))
        }
    }

    /// Two-state segmented button for the os-logo auto/manual selector.
    /// Mirrors the launch-mode and transport buttons stylistically.
    private func osModeButton(manual: Bool, label: LocalizedStringKey) -> some View {
        let isSelected = isOSManual == manual
        return Btn(style: isSelected ? .primary : .default, full: true, action: {
            isOSManual = manual
            if manual {
                HostOSDetectionState.markManuallySet(hostID: host.id)
            } else {
                HostOSDetectionState.clearManualFlag(hostID: host.id)
            }
        }) {
            Text(label)
                .font(Typography.ui(size: 13, weight: isSelected ? .semibold : .regular))
        }
    }

    private var derivedSessionName: String {
        let key = "\(compactUser)@\(compactAddress):\(compactPort)"
        return AutoTmuxScript.defaultSessionName(forHostKey: key)
    }

    private var autoTmuxDescription: String {
        switch selectedTransport {
        case .ssh:
            return String(
                localized: "Attach to per-host tmux session `\(derivedSessionName)`.",
                comment: "Auto-tmux description on SSH; the argument is a tmux session name"
            )
        case .mosh:
            return String(
                localized: "Start Mosh inside per-host tmux session `\(derivedSessionName)`.",
                comment: "Auto-tmux description on mosh; the argument is a tmux session name"
            )
        }
    }

    private var customLaunchPlaceholder: String {
        switch selectedTransport {
        case .ssh:
            return "exec tmux -CC new -s dev"
        case .mosh:
            return "exec zsh -l"
        }
    }

    private var customLaunchDescription: LocalizedStringResource {
        switch selectedTransport {
        case .ssh:
            return "Sent verbatim to the login shell on connect."
        case .mosh:
            return "Run by `mosh-server new -- <command>` as the initial command."
        }
    }

    // MARK: - Port field

    private var portField: some View {
        // The default SSH port, shown as placeholder text. Held in a String
        // so TextField takes its StringProtocol overload rather than treating
        // a bare literal as a translatable key — "22" is a number, not a word.
        let portPlaceholder = "22"
        return Field(label: "Port") {
            TextField(
                portPlaceholder,
                value: hostPortBinding,
                formatter: NumberFormatter.port
            )
            .font(Typography.code(size: 13))
            .foregroundStyle(T.fg)
            .keyboardType(.numberPad)
            .literalTextInput()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(T.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(T.border, lineWidth: 1)
            )
        }
    }

    private var selectedTransport: HostTransport {
        compactTransport
    }

    private var hostNameBinding: Binding<String> {
        $compactName
    }

    private var hostAddressBinding: Binding<String> {
        $compactAddress
    }

    private var hostUserBinding: Binding<String> {
        $compactUser
    }

    private var hostPortBinding: Binding<Int> {
        $compactPort
    }

    private func loadCompactDraftIfNeeded() {
        guard !compactDraftLoaded else { return }
        compactName = host.name
        compactAddress = host.address
        compactPort = host.port
        compactUser = host.user
        compactTransport = host.transport
        compactAgentForwarding = HostAgentForwardingDraft(enabled: HostAgentForwardingSettings.enabled(for: host.id, in: modelContext))
        compactPortForwardRules = RuleCodec.decode(host.portForwardRulesData)
        if let identity = host.identity,
           case .key(let keyID) = identity.credentialMode {
            compactIdentityKeyID = keyID
        } else {
            compactIdentityKeyID = nil
        }
        compactIdentityWasChanged = false
        compactDraftLoaded = true
    }

    private func saveCompactDraft() {
        guard compactSaveEnabled, saveHostDraft(requirePassword: isContinuationDraft) else { return }
        let hostID = host.id
        let savedRules = compactPortForwardRules
        Task {
            if let manager = tunnelsRegistry.manager(for: hostID) {
                await manager.reconcile(newRules: savedRules)
            }
        }
        if isContinuationDraft {
            onConnect(host, credentials.password, credentials.jumpPasswords)
        } else {
            onSave?()
        }
    }

    private func commitStagedHostFields(changes: inout HostEditorCredentialChanges) throws {
        host.name = compactName.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = compactAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        host.port = compactPort
        host.user = compactUser.trimmingCharacters(in: .whitespacesAndNewlines)
        host.transport = compactTransport
        host.setPortForwardRules(compactPortForwardRules)
        guard compactIdentityWasChanged else { return }
        if let id = compactIdentityKeyID {
            let name = storedKeys.first { $0.id == id }?.name ?? ""
            try changes.selectKey(id, name: name, for: host, in: modelContext)
        } else { host.identity = nil }
    }

    private func saveHostDraft(requirePassword: Bool, enrolling: Bool = false) -> Bool {
        var changes = HostEditorCredentialChanges()
        do {
            try compactAgentForwarding.save(host: host, in: modelContext, prepare: {
                try commitStagedHostFields(changes: &changes)
                if !enrolling {
                    // Storing a first-time password changes which field is visible.
                    let editedIdentity = isPhone && showsPasswordField ? editablePasswordIdentity : nil
                    try persistCredentialPasswordIfNeeded(required: requirePassword, changes: &changes)
                    if let editedIdentity, !credentials.password.isEmpty {
                        try changes.setPassword(credentials.password, for: editedIdentity.id)
                    }
                }
                try prepareContinuationJumpPasswordIdentitiesIfNeeded(changes: &changes)
            })
            editorError = nil
            return true
        } catch {
            editorError = error.localizedDescription
            do { try changes.rollBack(in: modelContext) }
            catch { editorError = error.localizedDescription }
            return false
        }
    }

    private func connectFromEditor() {
        guard connectEnabled, saveHostDraft(requirePassword: true) else { return }
        onConnect(host, credentials.password, credentials.jumpPasswords)
    }

    /// Enrollment replaces only the destination credential. A newly imported
    /// route may still contain password-backed bastions, so prepare those
    /// local-only credentials before opening the peer stream.
    private var preparedPeerAuthorizationAction: (() -> Void)? {
        guard let onAuthorizeFromPeer,
              compactAddress.trimmingCharacters(in: .whitespacesAndNewlines) == host.address,
              compactUser.trimmingCharacters(in: .whitespacesAndNewlines) == host.user,
              compactPort == host.port, compactTransport == host.transport,
              peerAuthorizationRouteIsRepairable else { return nil }
        return {
            guard saveHostDraft(requirePassword: false, enrolling: true) else { return }
            onAuthorizeFromPeer()
        }
    }

    /// Enrollment changes only the destination identity. Every bastion must
    /// therefore already be usable, or be a password/unconfigured hop for
    /// which this editor provides a local repair field. Missing key material
    /// and broken routes cannot be repaired by peer authorization.
    private var peerAuthorizationRouteIsRepairable: Bool {
        let resolution = HostJumpChainResolver.resolve(for: host, in: modelContext)
        guard !resolution.isBroken else { return false }
        return resolution.hops.allSatisfy { hop in
            switch hop.identity?.credentialMode {
            case nil, .some(.none), .some(.password):
                return true
            case .some(.key), .some(.legacyDevKey):
                return SessionRestoreEligibility.isRestorable(
                    host: hop,
                    storedKey: { keyID in
                        storedKeys.first(where: { $0.id == keyID })
                    }
                )
            }
        }
    }

    /// The plain password field means different things per idiom, because the
    /// two editors end differently. The iPad editor ends in Connect, so a typed
    /// password rides along with that one connection and the field is offered
    /// for any already-credentialed host. The compact editor ends in Save and
    /// never connects, so it is offered only where Save can act on it — a host
    /// that already authenticates by password — instead of being a control that
    /// silently discards whatever was typed into it.
    private var showsPasswordField: Bool {
        guard !isContinuationDraft, !destinationNeedsCredentialInput else {
            return false
        }
        return !isPhone || editablePasswordIdentity != nil
    }

    /// This host's own password identity, unless the identity picker has been
    /// pointed at a key during this edit. `nil` for key-backed, legacy-key and
    /// unconfigured hosts — none of which have a stored password to rewrite.
    private var editablePasswordIdentity: Identity? {
        if compactIdentityWasChanged, compactIdentityKeyID != nil { return nil }
        guard let identity = host.identity,
              case .password = identity.credentialMode else { return nil }
        return identity
    }

    private var destinationNeedsCredentialInput: Bool {
        if compactIdentityWasChanged {
            return compactIdentityKeyID == nil
        }
        guard let identity = host.identity else { return true }
        switch identity.credentialMode {
        case .none:
            return true
        case .password:
            guard let stored = try? KeychainHelper.password(
                forIdentityID: identity.id
            ) else { return true }
            return stored.isEmpty
        case .key(let keyID):
            return !storedKeys.contains(where: { $0.id == keyID })
        case .legacyDevKey:
            return false
        }
    }

    private var routeHasUnconfiguredCredential: Bool {
        let resolution = HostJumpChainResolver.resolve(for: host, in: modelContext)
        guard !resolution.isBroken else { return false }
        return resolution.hops.contains { hop in
            guard let identity = hop.identity else { return true }
            switch identity.credentialMode {
            case .none:
                return true
            case .password:
                guard let stored = try? KeychainHelper.password(
                    forIdentityID: identity.id
                ) else { return true }
                return stored.isEmpty
            case .key(let keyID):
                return !storedKeys.contains(where: { $0.id == keyID })
            case .legacyDevKey:
                return false
            }
        }
    }

    private var isCredentialSetupContext: Bool {
        isContinuationDraft
            || destinationNeedsCredentialInput
            || routeHasUnconfiguredCredential
    }

    /// A fresh continuation hop has public endpoint data but deliberately no
    /// credential classification. At the explicit Connect tap, classify only
    /// unconfigured hops as password-backed and retain the entered password in
    /// this device's existing ThisDeviceOnly Keychain boundary. That makes the
    /// one-time continuation setup honest for the complete route; no password
    /// enters SwiftData or either cross-device payload.
    private func prepareContinuationJumpPasswordIdentitiesIfNeeded(changes: inout HostEditorCredentialChanges) throws {
        guard isCredentialSetupContext else { return }

        for jumpHost in passwordJumpHosts {
            let label = jumpHost.name.isEmpty ? jumpHost.address : jumpHost.name
            let identity = changes.passwordIdentity(for: jumpHost, name: "\(label) password", in: modelContext)
            let enteredPassword = credentials.jumpPasswords[jumpHost.id] ?? ""
            if enteredPassword.isEmpty, hasStoredJumpPassword(for: jumpHost) {
                continue
            }
            guard !enteredPassword.isEmpty else {
                throw CredentialInputError(message: String(localized: "Enter a password for every unconfigured jump host."))
            }
            try changes.setPassword(enteredPassword, for: identity.id)
        }
    }

    private struct CredentialInputError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// A password entered for a continuation is a one-time setup cost. Keep it
    /// available for later one-tap continuations on this device, using the
    /// existing ThisDeviceOnly Keychain boundary. Nothing here is encodable by
    /// either cross-device descriptor.
    private func persistCredentialPasswordIfNeeded(required: Bool, changes: inout HostEditorCredentialChanges) throws {
        guard destinationNeedsCredentialInput else { return }
        guard !credentials.password.isEmpty else {
            guard !required else {
                throw CredentialInputError(message: onAuthorizeFromPeer == nil
                    ? String(localized: "Enter a password or choose a key before connecting.")
                    : String(localized: "Enter a password or authorize this device from your other device."))
            }
            return
        }

        let identity = changes.passwordIdentity(for: host, name: host.name.isEmpty ? "password" : "\(host.name) password", in: modelContext)
        try changes.setPassword(credentials.password, for: identity.id)
    }
}

private struct PageHeader: View {
    /// Already resolved — usually the host's own name.
    var title: String
    var onCancel: () -> Void
    var onDelete: (() -> Void)?

    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isPhone: Bool {
        CompactLayout.isPhone(horizontalSizeClass)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text(verbatim: title)
                    .font(Typography.heroTitle)
                    .foregroundStyle(T.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer()

                if let onDelete, !isPhone {
                    Btn("Delete", style: .danger, compact: true, action: onDelete)
                }
                if isPhone {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(T.fgMuted)
                            .frame(width: 44, height: 44)
                            .background(T.inputBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(T.border, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel")
                } else {
                    Btn("Cancel", style: .default, compact: true, action: onCancel)
                }
            }
            .padding(.top, 28)
            .padding(.bottom, 24)
            .padding(.horizontal, 40)

            Rectangle()
                .fill(T.border)
                .frame(height: 1)
        }
    }
}

private struct SegmentedTabBar: View {
    @Binding var selectedTab: Tab

    @Environment(\.designTokens) private var T

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { tab in
                Button { selectedTab = tab } label: {
                    VStack(spacing: 0) {
                        Text(tab.displayName)
                            .font(Typography.ui(size: 12))
                            .foregroundStyle(selectedTab == tab ? T.fg : T.fgMuted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        Rectangle()
                            .fill(selectedTab == tab ? T.accent : Color.clear)
                            .frame(height: 2)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 40)
        .overlay(alignment: .bottom) {
            Rectangle().fill(T.border).frame(height: 0.5)
        }
        .animation(.easeInOut(duration: 0.15), value: selectedTab)
    }
}

/// Every section the iPad tab strip exposes, on one compact row. Four equal
/// cells would be ~85pt inside a 390pt phone's 18pt page margins — narrower
/// than "connection" renders at 12pt mono, and Dynamic Type only widens it —
/// so the chips size to their own labels and the row scrolls once they stop
/// fitting. Nothing truncates, and selecting a chip reveals it.
///
/// Forwarding uses the same rule editor as iPad; connection fields and rules
/// are both staged until the bottom Save action, while the advanced, launch
/// and snippet controls write straight through as they do on iPad.
private struct CompactHostSectionPicker: View {
    @Binding var selectedTab: Tab
    @Environment(\.designTokens) private var T

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    sectionButton(.connection, title: "Connection")
                    sectionButton(.advanced, title: "Advanced")
                    sectionButton(.forwarding, title: "Tunnels")
                    sectionButton(.snippets, title: "Snippets")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onChange(of: selectedTab) { _, tab in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(tab, anchor: .center)
                }
            }
        }
        // A scroll view is greedy in both axes; without this the picker would
        // split the page's vertical space with the form scroll below it.
        .fixedSize(horizontal: false, vertical: true)
        .background(T.presentationBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(T.border).frame(height: 0.5)
        }
    }

    private func sectionButton(_ tab: Tab, title: LocalizedStringKey) -> some View {
        Button {
            selectedTab = tab
        } label: {
            Text(title)
                .font(Typography.ui(size: 12, weight: .medium))
                .foregroundStyle(selectedTab == tab ? T.fg : T.fgMuted)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(selectedTab == tab ? T.accentSoft : T.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(selectedTab == tab ? T.accent.opacity(0.6) : T.border, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .id(tab)
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return layout(sizes: sizes, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let positions = layout(sizes: sizes, width: bounds.width).positions

        for index in subviews.indices {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + positions[index].x, y: bounds.minY + positions[index].y),
                proposal: ProposedViewSize(sizes[index])
            )
        }
    }

    private func layout(sizes: [CGSize], width: CGFloat) -> (size: CGSize, positions: [CGPoint]) {
        guard !sizes.isEmpty else {
            return (.zero, [])
        }

        var positions: [CGPoint] = []
        var cursor = CGPoint.zero
        var lineHeight: CGFloat = 0
        var measuredWidth: CGFloat = 0

        for size in sizes {
            if cursor.x > 0 && cursor.x + size.width > width {
                cursor.x = 0
                cursor.y += lineHeight + spacing
                lineHeight = 0
            }

            positions.append(cursor)
            measuredWidth = max(measuredWidth, cursor.x + size.width)
            cursor.x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }

        return (
            CGSize(width: min(measuredWidth, width), height: cursor.y + lineHeight),
            positions
        )
    }
}

/// Bridges a `Binding<String?>` to a `Binding<String>` for TextField use.
/// Empty string maps back to `nil` so the persistence layer stores the
/// "unset" state as absent rather than as an empty string.
private func optionalStringBinding(_ source: Binding<String?>) -> Binding<String> {
    Binding(
        get: { source.wrappedValue ?? "" },
        set: { source.wrappedValue = $0.isEmpty ? nil : $0 }
    )
}

private extension NumberFormatter {
    static var port: NumberFormatter {
        let f = NumberFormatter()
        f.numberStyle = .none
        f.minimum = 1
        f.maximum = 65535
        f.allowsFloats = false
        return f
    }
}
