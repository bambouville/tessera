// Tessera/Settings/AboutSettingsView.swift
import SwiftUI

/// A license document bundled with the app. GPLv3 §6 requires conveying the
/// license TEXT with the object code (and mosh's COPYING.iOS exception is
/// conditional on providing it), so these render in-app from bundled files —
/// a hyperlink to gnu.org alone would not satisfy the license.
private enum BundledDocument: String, Identifiable, CaseIterable {
    case gpl
    case appStoreException
    case thirdPartyNotices
    case agentHostNotices

    var id: String { rawValue }

    var title: String {
        switch self {
        // "GNU GPL v3" is the licence's proper name — never translated.
        case .gpl: return "GNU GPL v3"
        case .appStoreException:
            return String(
                localized: "App Store Exception (COPYING.iOS)",
                comment: "Bundled document row in About. COPYING.iOS is a filename — keep it verbatim."
            )
        case .thirdPartyNotices:
            return String(
                localized: "Third-Party Licenses & Notices",
                comment: "Bundled document row in About"
            )
        case .agentHostNotices:
            return String(
                localized: "Agent Host Licenses & Notices",
                comment: "Bundled helper document title in About. Agent Host is a proper name."
            )
        }
    }

    private var resource: (name: String, ext: String?, subdirectory: String?) {
        switch self {
        case .gpl: return ("LICENSE", nil, nil)
        case .appStoreException: return ("COPYING", "iOS", nil)
        case .thirdPartyNotices: return ("ThirdPartyNotices", "txt", nil)
        case .agentHostNotices: return ("THIRD-PARTY-NOTICES", "txt", "agent-host")
        }
    }

    func loadText() -> String {
        guard let url = Bundle.main.url(forResource: resource.name, withExtension: resource.ext, subdirectory: resource.subdirectory),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return String(localized: "This document failed to load from the app bundle — please report this build issue at https://github.com/bambouville/tessera/issues")
        }
        return text
    }
}

struct AboutSettingsView: View {
    @Environment(\.designTokens) private var T
    @Environment(\.openURL) private var openURL
    @Environment(OnboardingController.self) private var onboarding

    @State private var presentedDocument: BundledDocument?

    private let sourceURL = URL(string: "https://github.com/bambouville/tessera")!
    private let licenseURL = URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!
    private let privacyPolicyURL = URL(string: "https://bambouville.github.io/tessera/privacy-policy")!

    var body: some View {
        Form {
            Section("Tessera") {
                TesseraLogo(size: 64).frame(maxWidth: .infinity).padding(.vertical)
                LabeledContent("Version", value: versionString)
                LabeledContent("Build", value: buildString)
                Button("Replay Walkthrough") { onboarding.startTour() }
                Button("What's New in 0.4.2") { onboarding.showWhatsNew() }
                    .accessibilityIdentifier("about-whats-new")
            }
            license
            acknowledgments
        }
        .formStyle(.grouped)
        .stackBoundary()
        .sheet(item: $presentedDocument) { document in
            BundledDocumentSheet(document: document)
        }
    }

    private var license: some View {
        Section("License") {
            Text("Tessera is free software, distributed under the GNU General Public License v3. You may use, study, share, and modify it under the terms of that license.")
                .font(.body)
                .foregroundStyle(T.fgMuted)
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: "© 2026 Bambouville Inc.")
                .font(.body)
                .foregroundStyle(T.fgMuted)

            Group {
                linkRow("View Source Code", systemImage: "chevron.left.forwardslash.chevron.right", url: sourceURL)
                linkRow("Privacy Policy", systemImage: "hand.raised", url: privacyPolicyURL)
                documentRow("View License (GPL-3.0)", systemImage: "doc.text", document: .gpl)
                documentRow("App Store Exception & Trademark Notice", systemImage: "doc.text", document: .appStoreException)
                linkRow("GPL-3.0 at gnu.org", systemImage: "safari", url: licenseURL)
            }
            .padding(.top, 2)
        }
    }

    private func linkRow(_ title: LocalizedStringKey, systemImage: String, url: URL) -> some View {
        Button {
            openURL(url)
        } label: {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.plain)
    }

    private func documentRow(_ title: LocalizedStringKey, systemImage: String, document: BundledDocument) -> some View {
        Button {
            presentedDocument = document
        } label: {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.plain)
    }

    private var acknowledgments: some View {
        Section("Acknowledgments") {
            Group {
                creditLine("SwiftTerm", "MIT License")
                creditLine("Citadel", "MIT License")
                creditLine("SwiftNIO SSH", "Apache License 2.0")
                creditLine("SwiftNIO, Swift Crypto & other Swift server libraries", "Apache License 2.0")
                creditLine("swift-markdown", "Apache License 2.0")
                creditLine("swift-cmark", "BSD 2-Clause License, MIT License")
                creditLine("shlex", "MIT License")
                creditLine("SQLite", String(localized: "Public domain", comment: "SQLite copyright status in About acknowledgments"))
                creditLine("simdjson", "MIT License")
                creditLine("musl libc", "MIT License")
                creditLine("LLVM libc++", "Apache License 2.0 with LLVM Exceptions")
                creditLine("LLVM libc++abi", "Apache License 2.0 with LLVM Exceptions")
                creditLine("LLVM libunwind", "Apache License 2.0 with LLVM Exceptions")
                creditLine("Zig", "MIT License")
                creditLine("Mosh (mobile shell)", "GNU GPL v3")
                creditLine("Protocol Buffers", "BSD 3-Clause License")
                creditLine("JetBrains Mono (bundled terminal font)", "SIL Open Font License 1.1")
                creditLine("Ubuntu, Debian, Linux (Tux) icons", "Font Awesome Free 6.x — CC BY 4.0")
                creditLine("Alpine Linux logo", "Wikimedia Commons — CC0 1.0")
            }

            documentRow("View Third-Party Licenses & Notices", systemImage: "doc.on.doc", document: .thirdPartyNotices)
                .padding(.top, 6)
            documentRow("View Agent Host Licenses & Notices", systemImage: "doc.on.doc", document: .agentHostNotices)
        }
    }

    /// Library and licence names render verbatim; descriptive copyright
    /// statuses such as public domain are localized by the caller.
    private func creditLine(_ what: String, _ source: String) -> some View {
        LabeledContent { Text(verbatim: source) } label: { Text(verbatim: what) }
    }

    private var versionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    private var buildString: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }
}

/// Full-text viewer for a bundled license document, using scaling system text
/// in a scroll view while preserving the document's contents.
private struct BundledDocumentSheet: View {
    let document: BundledDocument

    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                Text(document.loadText())
                    .font(.body)
                    .foregroundStyle(T.fgMuted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
        }
        .background(T.presentationBg)
        .modifier(NativeSheetChrome(title: Text(verbatim: document.title), onClose: { dismiss() }))
        .stackBoundary()
    }
}
