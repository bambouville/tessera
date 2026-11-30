import NIOSSH
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct KnownHostsPageView: View {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var rows: [KnownHostsStore.DisplayRow] = []
    @State private var filter: Filter = .all
    @State private var expandedIDs: Set<String> = []
    @State private var exportDocument: KnownHostsTextDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var importURL: URL?
    @State private var importReview: KnownHostsImportReview?
    @State private var notice: String?
    @State private var removalCandidate: KnownHostsStore.DisplayRow?

    // The table cells render Dynamic-Type-scaling mono text; scale the fixed
    // column widths with it so larger text sizes don't wrap or collide.
    @ScaledMetric(relativeTo: .body) private var algoColumnWidth: CGFloat = 90
    @ScaledMetric(relativeTo: .body) private var addedColumnWidth: CGFloat = 140
    @ScaledMetric(relativeTo: .body) private var statusColumnWidth: CGFloat = 110

    private var isPhone: Bool {
        CompactLayout.isPhone(horizontalSizeClass)
    }

    private enum Filter: Hashable {
        case all
        case ok
        case stale
        case changed
    }

    var body: some View {
        List {
            Section("Known Hosts") {
                headerActions
                Picker("Status", selection: $filter) {
                    Text("All").tag(Filter.all)
                    Text("Verified").tag(Filter.ok)
                    Text("Stale").tag(Filter.stale)
                    Text("Changed").tag(Filter.changed)
                }
                .pickerStyle(.menu)
            }
            if changedCount > 0 {
                Section { Text(verbatim: mismatchMessage).foregroundStyle(.red) }
            }
            Section("Known Hosts") {
                ForEach(filteredRows) { row in
                    DisclosureGroup(isExpanded: Binding(
                        get: { expandedIDs.contains(row.id) },
                        set: { expanded in
                            if expanded { expandedIDs.insert(row.id) }
                            else { expandedIDs.remove(row.id) }
                        }
                    )) {
                        expandedDetail(row)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.host).font(.system(.body, design: .monospaced))
                            Text(verbatim: "\(row.algorithm) · \(formatDate(row.firstSeen)) · \(statusLabel(row.status))")
                                .font(.footnote).foregroundStyle(.secondary)
                            if row.matchedPeerLabel != nil { Text("Matched Peer").font(.footnote) }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .confirmationDialog("Remove", isPresented: Binding(
            get: { removalCandidate != nil },
            set: { if !$0 { removalCandidate = nil } }
        ), titleVisibility: .visible) {
            if let row = removalCandidate {
                Button("Remove", role: .destructive) {
                    removalCandidate = nil
                    Task { await remove(row) }
                }
            }
            Button("Cancel", role: .cancel) { removalCandidate = nil }
        }
        .stackBoundary()
        .accessibilityIdentifier("known-hosts-page")
        .task { await reload() }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .plainText,
            defaultFilename: "known_hosts"
        ) { result in
            if case .failure(let error) = result {
                notice = String(
                    localized: "Export failed: \(error.localizedDescription)",
                    comment: "known_hosts export failure"
                )
            }
            exportDocument = nil
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            do { importURL = try result.get().first }
            catch { notice = String(localized: "Import Failed: \(error.localizedDescription)") }
        }
        .task(id: importURL) {
            guard let importURL else { return }
            await prepareImport(from: importURL)
        }
        .sheet(item: $importReview) { review in
            KnownHostsImportReviewSheet(
                plan: review.plan,
                onCancel: { importReview = nil },
                onConfirm: {
                    Task { @MainActor in
                        do {
                            let summary = try await KnownHostsStore.shared
                                .applyConfirmedOpenSSHImport(review.plan.entries)
                            importReview = nil
                            await reload()
                            // Whole sentence per outcome. The conflict half
                            // used to be appended as a clause, which fixes the
                            // English comma-and-participle shape on every
                            // language that does not build sentences that way.
                            notice = summary.stalePlanConflicts == 0
                                ? String(
                                    localized: "Imported \(summary.added) added, \(summary.replaced) replaced, \(summary.unchanged) unchanged",
                                    comment: "known_hosts import result"
                                )
                                : String(
                                    localized: "Imported \(summary.added) added, \(summary.replaced) replaced, \(summary.unchanged) unchanged, \(summary.stalePlanConflicts) skipped because Known Hosts changed during review",
                                    comment: "known_hosts import result when some entries were skipped"
                                )
                        } catch {
                            notice = String(
                                localized: "Import was not saved and Known Hosts was not changed: \(error.localizedDescription)",
                                comment: "known_hosts import failure"
                            )
                        }
                    }
                }
            )
        }
        .alert("Known Hosts", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("OK") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        Button("Export") {
            Task { @MainActor in
                exportDocument = KnownHostsTextDocument(
                    text: await KnownHostsStore.shared.openSSHExportText()
                )
                showExporter = true
            }
        }
        .disabled(rows.isEmpty)
        .opacity(rows.isEmpty ? 0.45 : 1)
        .accessibilityHint("Exports public host keys and fingerprints as an OpenSSH known hosts file")

        Button("Import") {
            showImporter = true
        }
        .disabled(importURL != nil)
        .accessibilityHint("Reviews an OpenSSH known hosts file before merging it")
    }

    private func expandedDetail(_ row: KnownHostsStore.DisplayRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if row.status == .changed {
                Text("⚠ Remote host identification has changed. Man-in-the-middle attack, or server key was rotated.")
                    .font(.body)
                    .foregroundStyle(T.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .background(T.red.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .padding(.bottom, 4)
            }

            fingerprintLine(
                label: "Current Fingerprint: ",
                value: row.fingerprint,
                valueColor: T.fg
            )

            if let peer = row.matchedPeerLabel {
                Text("Matched \(peer) at trust time")
                    .font(.body)
                    .foregroundStyle(T.green)
            }

            if let previousFingerprint = row.previousFingerprint {
                fingerprintLine(
                    label: "Previous Fingerprint: ",
                    value: previousFingerprint,
                    valueColor: T.fgDim
                )
            }

            if let pendingFingerprint = row.pendingFingerprint, row.status == .changed {
                fingerprintLine(
                    label: "New Fingerprint: ",
                    value: pendingFingerprint,
                    valueColor: T.fg
                )
            }

            expandedActions(row)
        }
            .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func expandedActions(_ row: KnownHostsStore.DisplayRow) -> some View {
        Button("Copy Fingerprint") {
            UIPasteboard.general.string = row.fingerprint
        }

        if row.status == .changed {
            Button("Accept New Key") {
                Task { await acceptNewKey(row) }
            }
        }

        Button("Remove", role: .destructive) { removalCandidate = row }
    }

    private func fingerprintLine(label: LocalizedStringKey, value: String, valueColor: Color) -> some View {
        (Text(label)
            .foregroundColor(T.fgMuted)
        + Text(verbatim: value)
            .font(.system(.body, design: .monospaced))
            .foregroundColor(valueColor))
            .font(.body)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private var filteredRows: [KnownHostsStore.DisplayRow] {
        switch filter {
        case .all:
            rows
        case .ok:
            rows.filter { $0.status == .ok }
        case .stale:
            rows.filter { $0.status == .stale }
        case .changed:
            rows.filter { $0.status == .changed }
        }
    }

    private var changedCount: Int {
        rows.filter { $0.status == .changed }.count
    }

    private var mismatchMessage: String {
        String(
            localized: "\(changedCount) host keys have changed since last connect — review before reconnecting",
            comment: "Known Hosts warning banner. Pluralized on the number of changed host keys."
        )
    }

    private func statusColor(_ status: KnownHostsStore.HostStatus) -> Color {
        switch status {
        case .ok:
            return T.green
        case .stale:
            return T.amber
        case .changed:
            return T.red
        }
    }

    private func statusLabel(_ status: KnownHostsStore.HostStatus) -> String {
        switch status {
        case .ok:
            return String(localized: "Verified", comment: "Known-host row status")
        case .stale:
            return String(localized: "Stale", comment: "Known-host row status")
        case .changed:
            return String(localized: "Mismatch", comment: "Known-host row status: the host key changed")
        }
    }

    private func formatDate(_ date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }

    @MainActor
    private func reload() async {
        rows = await KnownHostsStore.shared.list()
        let liveIDs = Set(rows.map(\.id))
        expandedIDs.formIntersection(liveIDs)
    }

    @MainActor
    private func acceptNewKey(_ row: KnownHostsStore.DisplayRow) async {
        guard let keyString = row.pendingKeyString else { return }

        do {
            let key = try NIOSSHPublicKey(openSSHPublicKey: keyString)
            await KnownHostsStore.shared.trust(key, for: row.id)
            await reload()
        } catch {
            DiagnosticLogStore.appendKnownHosts("accept-new-key failed error='\(error)'")
        }
    }

    @MainActor
    private func remove(_ row: KnownHostsStore.DisplayRow) async {
        await KnownHostsStore.shared.remove(endpoint: row.id)
        await reload()
    }

    @MainActor
    private func prepareImport(from url: URL) async {
        defer { if !Task.isCancelled { importURL = nil } }
        do {
            let plan = try await KnownHostsOpenSSHCodec.importPlan(
                from: url, existingFingerprints: await KnownHostsStore.shared.fingerprintsByEndpoint
            )
            guard !Task.isCancelled else { return }
            importReview = KnownHostsImportReview(plan: plan)
        } catch {
            guard !Task.isCancelled else { return }
            switch error {
            case CocoaError.fileReadTooLarge:
                notice = String(localized: "Import failed: known_hosts files must be 1 MiB or smaller.")
            case CocoaError.fileReadInapplicableStringEncoding:
                notice = String(localized: "Import failed: the selected file is not UTF-8 text.")
            default:
                notice = String(localized: "Import Failed: \(error.localizedDescription)")
            }
        }
    }
}

private struct KnownHostsTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }

    let text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

private struct KnownHostsImportReview: Identifiable {
    let id = UUID()
    let plan: KnownHostsOpenSSHImportPlan
}

private struct KnownHostsImportReviewSheet: View {
    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss

    let plan: KnownHostsOpenSSHImportPlan
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    Text("Nothing changes until you confirm. Replacements preserve the prior fingerprint in Known Hosts for review.")
                        .font(.body)
                        .foregroundStyle(T.fgDim)
                        .fixedSize(horizontal: false, vertical: true)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            summaryTags
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            summaryTags
                        }
                    }
                    .padding(.vertical, 10)

                    if plan.entries.isEmpty {
                        Text("No importable host pins were found.")
                            .font(Typography.ui(size: 12))
                            .foregroundStyle(T.fgDim)
                    } else {
                        reviewSection("Parsed Entries") {
                            ForEach(plan.entries.indices, id: \.self) { index in
                                let entry = plan.entries[index]
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(entry.endpoint)
                                            .font(Typography.code(size: 12, weight: .medium))
                                            .foregroundStyle(T.fg)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 8)
                                        summaryTag(
                                            entry.action.rawValue,
                                            color: actionColor(entry.action)
                                        )
                                    }
                                    Text(verbatim: entry.fingerprint)
                                        .font(Typography.code(size: 10))
                                        .foregroundStyle(T.fgDim)
                                        .textSelection(.enabled)
                                    if entry.action == .replace,
                                       let prior = entry.expectedPriorFingerprint {
                                        Text("Replaces \(Text(prior).font(Typography.code(size: 10)))")
                                            .font(Typography.ui(size: 10))
                                            .foregroundStyle(T.amber)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(.vertical, 8)
                            }
                        }
                    }

                    if !plan.rejections.isEmpty {
                        reviewSection("Rejected Lines") {
                            ForEach(plan.rejections.indices, id: \.self) { index in
                                let rejection = plan.rejections[index]
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Line \(rejection.lineNumber) · \(rejection.reason)")
                                        .font(Typography.ui(size: 11, weight: .medium).monospacedDigit())
                                        .foregroundStyle(T.red)
                                    Text(verbatim: rejection.source)
                                        .font(Typography.code(size: 10))
                                        .foregroundStyle(T.fgDim)
                                        .lineLimit(3)
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }

                    if !plan.warnings.isEmpty {
                        reviewSection("Warnings") {
                            ForEach(plan.warnings.indices, id: \.self) { index in
                                Text(plan.warnings[index])
                                    .font(Typography.ui(size: 10))
                                    .foregroundStyle(T.amber)
                                    .padding(.vertical, 4)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(T.bg.ignoresSafeArea())
            .navigationTitle("Review Known Hosts Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmButtonLabel) {
                        onConfirm()
                    }
                    .modifier(NativeButtonStyle(prominent: true))
                    .disabled(plan.addCount + plan.replaceCount == 0)
                }
            }
        }
        .laptopSheetDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func actionColor(_ action: KnownHostsOpenSSHImportPlan.Action) -> Color {
        switch action {
        case .add: T.green
        case .replace: T.amber
        case .unchanged: T.fgDim
        }
    }

    private var confirmButtonLabel: String {
        String(
            localized: "Import \(plan.addCount) · Replace \(plan.replaceCount)",
            comment: "known_hosts import confirm button; counts of entries to add and to replace"
        )
    }

    @ViewBuilder
    private var summaryTags: some View {
        summaryTag("add \(plan.addCount)", color: T.green)
        summaryTag("replace \(plan.replaceCount)", color: T.amber)
        summaryTag("unchanged \(plan.unchangedCount)", color: T.fgDim)
        if !plan.rejections.isEmpty {
            summaryTag("rejected \(plan.rejections.count)", color: T.red)
        }
    }

    private func summaryTag(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(Typography.ui(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(color.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func reviewSection<Content: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Section {
            content()
        } header: {
            Text(title)
                .font(Typography.ui(size: 11, weight: .medium))
                .foregroundStyle(T.fgMuted)
                .padding(.top, 10)
        }
    }
}
