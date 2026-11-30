// Tessera/Files/UploadSheetView.swift
//
// Share-in Upload sheet (design mockup §5): pick host, pick
// destination, go. Connected hosts sort first; picking the temp
// destination auto-enables "paste path" (the one-gesture "paste a file
// into the session" flow). Never auto-connects: a disconnected host's
// upload runs over the lazily-connected FileBridge when the user taps
// Upload — an explicit gesture — and its CTA reads "connect & upload".
// SessionRestoreSheet is the structural exemplar; FilesPanelView the
// visual one (mono type, hairlines, monochrome glyphs).

import SwiftUI

struct UploadSheetView: View {
    let request: UploadRequest
    /// Live rows (any order; the sheet sorts active → connected →
    /// rest). Observed, so state flips land while presented.
    let model: UploadSheetModel
    private var candidates: [UploadHostCandidate] { model.candidates }
    var onUpload: (UploadHostCandidate, UploadDestination, _ pastePath: Bool) -> UploadExecution?
    var onContinueInBackground: (UploadExecution) -> Bool
    var onCancel: () -> Void
    /// Asks the owner to fetch the selected host's cwd on demand (one
    /// bridge exec) when the mirror doesn't know it yet; the refreshed
    /// candidates flow back in and enable the cwd row live.
    var onResolveCwd: ((UploadHostCandidate) -> Void)? = nil

    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var selectedHostID: UUID?
    private enum DestinationKind: String { case cwd, temp }
    @State private var destinationKind: DestinationKind = .temp
    @State private var pastePath = false
    /// The remembered destination was cwd but none was known at
    /// adoption time — upgrade back to cwd if one arrives.
    @State private var forcedTempForMissingCwd = false
    /// Row order captured once at presentation. Live refreshes update
    /// each row's status in place but must not reshuffle the list —
    /// hosts walking connecting…→connected mid-sheet made rows swap
    /// tiers under the user's finger (they tap a POSITION).
    @State private var frozenOrder: [UUID] = []
    @State private var execution: UploadExecution?
    @State private var confirmCancellation = false
    @State private var confirmBackground = false
    @State private var backgroundHandoffFailure: String?

    private var sortedCandidates: [UploadHostCandidate] {
        candidates.sorted { a, b in
            if a.isActiveSession != b.isActiveSession { return a.isActiveSession }
            if a.isConnected != b.isConnected { return a.isConnected }
            if a.isConnecting != b.isConnecting { return a.isConnecting }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
    }

    /// What the list renders: the presentation-time order with fresh
    /// row data swapped in; hosts added later (none expected) append.
    private var displayCandidates: [UploadHostCandidate] {
        guard !frozenOrder.isEmpty else { return sortedCandidates }
        var byID: [UUID: UploadHostCandidate] = [:]
        for candidate in candidates { byID[candidate.id] = candidate }
        var rows = frozenOrder.compactMap { byID[$0] }
        let known = Set(frozenOrder)
        rows.append(contentsOf: sortedCandidates.filter { !known.contains($0.id) })
        return rows
    }

    /// Paste-path is meaningful while a session is connected OR still
    /// auto-reconnecting: the injection target resolves when the upload
    /// completes, by which point a reconnect has usually landed.
    private var selectionCanReceivePastePath: Bool {
        guard let selection else { return false }
        return selection.isConnected || selection.isConnecting
    }

    private var selection: UploadHostCandidate? {
        displayCandidates.first { $0.id == selectedHostID } ?? displayCandidates.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // Outside the scroll view, which is disabled (dimmed) mid-transfer.
            if let execution, execution.item.phase.isUploadInProgress {
                uploadProgress(execution)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fileRow

                    if let failureMessage {
                        Label(failureMessage, systemImage: "exclamationmark.triangle")
                            .font(Typography.ui(size: 11))
                            .foregroundStyle(T.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("upload.failure")
                    }

                    sectionLabel("Host")
                    VStack(spacing: 6) {
                        ForEach(displayCandidates) { candidate in
                            hostRow(candidate)
                        }
                    }

                    sectionLabel("Destination")
                    VStack(spacing: 6) {
                        cwdRow
                        tempRow
                    }

                    ToggleRow(
                        title: "Paste Path into Active Session",
                        subtitle: pasteSubtitle,
                        isOn: Binding(
                            get: { pastePath && selectionCanReceivePastePath },
                            set: { value in
                                pastePath = UploadPastePathMemory.set(
                                    value, hostID: selection?.id
                                )
                            }
                        )
                    )
                    .disabled(!selectionCanReceivePastePath)
                    .opacity(selectionCanReceivePastePath ? 1 : 0.4)
                    .padding(.top, 2)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .background(T.presentationBg)
            .disabled(execution?.item.phase.isUploadInProgress == true)

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(NativeSheetActions(title: Text("Upload to Host"), onCancel: cancelTapped) {
            if let execution, execution.item.phase.isUploadInProgress {
                backgroundProgressButton(execution)
            } else {
                Button(failureMessage == nil ? uploadTitle : "Try Again", action: submit)
                    .modifier(NativeButtonStyle(prominent: true))
            }
        })
        .presentationDetents([.large])
        .stackBoundary()
        // Every exit must run the owner's staging/inbox cleanup. During a
        // transfer this also prevents a gesture dismissal from orphaning the
        // only foreground controls; before/after it, the explicit Cancel
        // button remains the predictable cleanup path.
        .interactiveDismissDisabled()
        .onAppear {
            frozenOrder = sortedCandidates.map(\.id)
            adoptSelectionDefaults(for: selection)
            requestCwdIfMissing()
        }
        .onChange(of: selection?.isConnected) { _, _ in
            // A host that finishes auto-reconnecting while the sheet is
            // up can have its cwd fetched now.
            requestCwdIfMissing()
        }
        .onChange(of: selection?.sessionCwd) { _, cwd in
            guard let cwd, !cwd.isEmpty, forcedTempForMissingCwd else { return }
            // The user's remembered preference was cwd; honor it now
            // that one is known.
            destinationKind = .cwd
            forcedTempForMissingCwd = false
        }
        .confirmationDialog(
            "Cancel This Upload?",
            isPresented: $confirmCancellation,
            titleVisibility: .visible
        ) {
            Button("Cancel Upload", role: .destructive, action: cancelTransfer)
            Button("Keep Uploading", role: .cancel) {}
        } message: {
            Text("The transfer will stop, the partial remote file will be removed, and its path will not be pasted into the terminal.")
        }
        .confirmationDialog(
            "Continue Upload in Background?",
            isPresented: $confirmBackground,
            titleVisibility: .visible
        ) {
            Button("Continue in Background", action: continueInBackground)
            Button("Keep Sheet Open", role: .cancel) {}
        } message: {
            Text("Tessera will not paste into the terminal. When the upload finishes, its remote path will be copied to the clipboard instead.")
        }
    }

    /// Fetch is worthwhile only for a connected selection with no
    /// known cwd; the owner dedups in-flight requests.
    private func requestCwdIfMissing() {
        guard let selection, selection.isConnected,
              selection.sessionCwd == nil else { return }
        onResolveCwd?(selection)
    }

    // MARK: - Rows

    private var fileRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc")
                .font(.system(size: 16, weight: .light))
                .foregroundStyle(T.fgMuted)
                .frame(width: 34, height: 34)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(T.border, lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 2) {
                Text(request.displayName)
                    .font(Typography.code(size: 13))
                    .foregroundStyle(T.fg)
                    .lineLimit(1)
                Text(verbatim: fileSubtitle)
                    .font(Typography.ui(size: 11).monospacedDigit())
                    .foregroundStyle(T.fgMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(T.border, lineWidth: 0.5))
    }

    private func hostRow(_ candidate: UploadHostCandidate) -> some View {
        let selected = candidate.id == selection?.id
        return Button {
            selectedHostID = candidate.id
            adoptSelectionDefaults(for: candidate)
            requestCwdIfMissing()
        } label: {
            HStack(spacing: 8) {
                StatusDot(
                    color: candidate.isConnected
                        ? T.green
                        : candidate.isConnecting ? T.amber
                        : candidate.isFailed ? T.red : T.fgFaint,
                    pulse: candidate.isConnecting,
                    size: 6
                )
                Text(candidate.label)
                    .font(Typography.ui(size: 13))
                    .foregroundStyle(T.fg)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(hostStatus(candidate))
                    .font(Typography.ui(size: 11))
                    .foregroundStyle(T.fgDim)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? T.accent : T.border, lineWidth: selected ? 1 : 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var cwdRow: some View {
        let cwd = selection?.sessionCwd
        return destinationRow(
            kind: .cwd,
            systemImage: "link",
            title: cwd.map(abbreviateHome) ?? String(localized: "No session cwd"),
            detail: "Session cwd",
            enabled: cwd != nil
        )
    }

    private var tempRow: some View {
        destinationRow(
            kind: .temp,
            systemImage: "clock",
            title: "~/" + RemoteFilesConstants.tempDirectory + "/",
            detail: "Temp · auto-cleans after \(reaperDays) d",
            enabled: true
        )
    }

    private func destinationRow(
        kind: DestinationKind,
        systemImage: String,
        /// Already resolved: a remote path, or the empty-state stand-in.
        title: String,
        detail: LocalizedStringKey,
        enabled: Bool
    ) -> some View {
        let selected = destinationKind == kind
        return Button {
            destinationKind = kind
            // Mockup: picking temp auto-enables paste path — temp files
            // exist only to be referenced by path. Re-picking re-enables;
            // the user can still switch the toggle off afterwards.
            if kind == .temp, selectionCanReceivePastePath { pastePath = true }
            persistDestinationChoice(kind)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .light))
                    .foregroundStyle(selected ? T.accent : T.fgMuted)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(enabled ? Typography.code(size: 13) : Typography.ui(size: 13))
                    .foregroundStyle(T.fg)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 8)
                Text(detail)
                    .font(Typography.ui(size: 11).monospacedDigit())
                    .foregroundStyle(T.fgDim)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? T.accent : T.border, lineWidth: selected ? 1 : 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Typography.ui(size: 11, weight: .medium))
            .foregroundStyle(T.fgDim)
            .padding(.top, 2)
    }

    // MARK: - Derived text

    private var fileSubtitle: String {
        var parts: [String] = []
        if let size = request.fileSize {
            parts.append(ByteCountFormatter.string(
                fromByteCount: Int64(size), countStyle: .file))
        }
        if let hint = request.sourceHint {
            parts.append(String(
                localized: "From \(hint)",
                comment: "Upload-sheet file subtitle naming the source app or ingress surface"
            ))
        }
        return parts.isEmpty ? String(localized: "File") : parts.joined(separator: " · ")
    }

    private func hostStatus(_ candidate: UploadHostCandidate) -> String {
        if candidate.isActiveSession { return String(localized: "Connected · active session") }
        if candidate.isConnected { return String(localized: "Connected") }
        if candidate.isConnecting { return String(localized: "Connecting…") }
        if candidate.isFailed { return String(localized: "Reconnect failed") }
        return String(localized: "Connect on upload…")
    }

    /// The session label interpolates in as a `%@` argument, so translators
    /// can move it to wherever the sentence needs it in their language.
    private var pasteSubtitle: LocalizedStringKey {
        guard let selection, selectionCanReceivePastePath else {
            return "Needs a live session on the selected host"
        }
        if selection.isConnecting {
            return "Types the file's remote path into \(selection.label) once its session finishes connecting"
        }
        return "Types the file's remote path into \(selection.label) after upload — on by default for temp"
    }

    private var uploadTitle: LocalizedStringKey {
        // Connecting counts as "Upload": the transfer rides the file
        // bridge, which connects on its own regardless of the terminal
        // session's reconnect progress.
        guard let selection else { return "Upload" }
        return (selection.isConnected || selection.isConnecting)
            ? "Upload" : "Connect & Upload"
    }

    private var failureMessage: String? {
        if let backgroundHandoffFailure { return backgroundHandoffFailure }
        guard let execution else { return nil }
        if case .failed(let message) = execution.item.phase { return message }
        return nil
    }

    /// The transfer's progress, under the toolbar: a bar once the size is
    /// known, a spinner before. VoiceOver reads it from the Background button.
    @ViewBuilder
    private func uploadProgress(_ execution: UploadExecution) -> some View {
        Group {
            if let fraction = execution.item.phase.uploadProgressFraction {
                ProgressView(value: max(0, min(1, fraction))).tint(T.accent)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func backgroundProgressButton(_ execution: UploadExecution) -> some View {
        Button {
            if execution.requestedForegroundPaste {
                confirmBackground = true
            } else {
                continueInBackground()
            }
        } label: {
            // A toolbar shows a Label's icon alone; the title says what it does.
            Text("Background")
        }
        .modifier(NativeButtonStyle())
        .disabled(execution.item.phase.isCancellingUpload)
        .accessibilityIdentifier("upload.background")
        .accessibilityValue(execution.item.phase.uploadAccessibilityProgress)
    }

    private var reaperDays: Int {
        let stored = UserDefaults.standard.integer(forKey: RemoteFilesConstants.reaperDaysKey)
        return stored > 0 ? stored : RemoteFilesConstants.defaultReaperDays
    }

    private func abbreviateHome(_ path: String) -> String {
        // Cosmetic only — the sheet doesn't know the remote $HOME, so
        // abbreviate the common Linux/macOS layouts.
        for prefix in ["/home/", "/Users/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                return "~" + rest[slash...]
            }
            return "~"
        }
        return path
    }

    // MARK: - Selection defaults / persistence

    /// Applies the per-host destination memory (falling back to the
    /// app-wide default), and the paste-path convention for it.
    private func adoptSelectionDefaults(for candidate: UploadHostCandidate?) {
        guard let candidate else { return }
        let defaults = UserDefaults.standard
        let remembered = defaults.string(
            forKey: RemoteFilesConstants.lastDestinationKey(hostID: candidate.id))
            ?? defaults.string(forKey: RemoteFilesConstants.defaultDestinationKey)
        var kind = remembered.flatMap(DestinationKind.init(rawValue:)) ?? .temp
        if kind == .cwd, candidate.sessionCwd == nil {
            kind = .temp
            forcedTempForMissingCwd = true
        } else {
            forcedTempForMissingCwd = false
        }
        destinationKind = kind
        pastePath = UploadPastePathMemory.adopt(
            hostID: candidate.id,
            isTemp: kind == .temp,
            canReceive: candidate.isConnected || candidate.isConnecting,
            defaults: defaults
        )
    }

    private func persistDestinationChoice(_ kind: DestinationKind) {
        guard let selection else { return }
        UserDefaults.standard.set(
            kind.rawValue,
            forKey: RemoteFilesConstants.lastDestinationKey(hostID: selection.id))
    }

    private func submit() {
        guard let selection else { return }
        let destination: UploadDestination
        if destinationKind == .cwd, let cwd = selection.sessionCwd {
            destination = .sessionCwd(cwd)
        } else {
            destination = .temp
        }
        execution = onUpload(
            selection,
            destination,
            pastePath && selectionCanReceivePastePath
        )
    }

    private func cancelTapped() {
        guard let execution, execution.item.phase.isUploadInProgress else {
            onCancel()
            return
        }
        if execution.requestedForegroundPaste {
            confirmCancellation = true
        } else {
            cancelTransfer()
        }
    }

    private func cancelTransfer() {
        guard let execution else { return }
        if execution.queue.cancel(execution.item, reason: .user) {
            execution.delivery = .none
        }
    }

    private func continueInBackground() {
        guard let execution else { return }
        if !onContinueInBackground(execution) {
            backgroundHandoffFailure = String(localized: "Tessera couldn't obtain background time. Keep this sheet open or cancel the upload.")
        }
    }
}

private extension UploadExecution {
    var requestedForegroundPaste: Bool {
        if case .foreground(pastePath: true) = delivery { return true }
        return false
    }
}

private extension TransferPhase {
    var isUploadInProgress: Bool {
        switch self {
        case .queued, .running, .cancelling:
            return true
        case .completed, .failed, .cancelled:
            return false
        }
    }

    var isCancellingUpload: Bool {
        if case .cancelling = self { return true }
        return false
    }

    var uploadProgressFraction: Double? {
        switch self {
        case .running(let fraction), .cancelling(let fraction):
            return fraction
        case .queued:
            return 0
        case .completed:
            return 1
        case .failed, .cancelled:
            return nil
        }
    }

    var uploadAccessibilityProgress: String {
        if case .cancelling = self { return String(localized: "Cancelling") }
        guard let fraction = uploadProgressFraction else {
            return String(localized: "Upload in progress")
        }
        return String(localized: "\(Int((fraction * 100).rounded())) percent uploaded")
    }
}

#Preview("Upload sheet", traits: .fixedLayout(width: 460, height: 640)) {
    let model = UploadSheetModel()
    model.candidates = [
        UploadHostCandidate(
            id: UUID(), label: "qi@perch", isConnected: true, isConnecting: false,
            isActiveSession: true, sessionCwd: "/home/qi/projects/dashboard"),
        UploadHostCandidate(
            id: UUID(), label: "qi@mini", isConnected: false, isConnecting: true,
            isActiveSession: false, sessionCwd: nil),
        UploadHostCandidate(
            id: UUID(), label: "root@vps-fra", isConnected: false, isConnecting: false,
            isActiveSession: false, sessionCwd: nil),
    ]
    return UploadSheetView(
        request: UploadRequest(
            stagedURL: URL(fileURLWithPath: "/tmp/IMG_4211.png"),
            displayName: "IMG_4211.png",
            fileSize: 1_887_437,
            sourceHint: "Photos"
        ),
        model: model,
        onUpload: { _, _, _ in nil },
        onContinueInBackground: { _ in true },
        onCancel: {}
    )
    .environment(\.designTokens, DesignTokens.make(mode: .dark, accent: .blue))
}

/// Automatic defaults never write a preference; only the toggle's setter does.
enum UploadPastePathPolicy {
    static func selection(remembered: Bool?, isTemp: Bool, canReceive: Bool) -> Bool {
        canReceive && (remembered ?? isTemp)
    }
}

/// The sheet's per-host adoption and explicit toggle setter. Adoption is read-only.
enum UploadPastePathMemory {
    static func adopt(
        hostID: UUID, isTemp: Bool, canReceive: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        UploadPastePathPolicy.selection(
            remembered: defaults.object(forKey: RemoteFilesConstants.lastPastePathKey(hostID: hostID)) as? Bool,
            isTemp: isTemp,
            canReceive: canReceive
        )
    }

    /// Returns the local toggle value even when no host is selected.
    static func set(_ value: Bool, hostID: UUID?, defaults: UserDefaults = .standard) -> Bool {
        if let hostID {
            defaults.set(value, forKey: RemoteFilesConstants.lastPastePathKey(hostID: hostID))
        }
        return value
    }
}
