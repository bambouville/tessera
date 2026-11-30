import SwiftUI

/// The explanation scrolls on short screens; done stays above the keyboard.
struct WhatsNewCard: View {
    let isPhone: Bool
    let onDone: () -> Void

    struct Feature: Identifiable {
        let id: String
        let glyph: String
        let title: LocalizedStringResource
        let detail: LocalizedStringResource
    }

    static let features: [Feature] = [
        Feature(id: "look", glyph: "paintbrush", title: "A New Look",
                detail: "Tessera now uses the system font, lists, menus and sheets, with glass bars over your work."),
        Feature(id: "changes", glyph: "archivebox", title: "Review an Agent's Changes",
                detail: "Artifacts shows a working tree's diff. Comment on lines; they reach the agent when its turn ends."),
        Feature(id: "comments", glyph: "doc.text", title: "Comment on Docs and Pages",
                detail: "Mark up a Markdown file or a forwarded page and send your notes to an agent."),
        Feature(id: "links", glyph: "link", title: "Open Terminal Links",
                detail: "Touch and hold a link or file path in the terminal to open it in Artifacts or the browser, or to copy it."),
        Feature(id: "forwarding", glyph: "key", title: "Agent Forwarding",
                detail: "Let a host use your key for git and SSH. Every signature asks for Face ID."),
        Feature(id: "threads", glyph: "sparkles", title: "Pane to Thread",
                detail: "The sparkle in a pane's header opens its agent's thread, and the thread shows what the agent is doing beside its title."),
        Feature(id: "prompts", glyph: "list.bullet", title: "Prompt Bar",
                detail: "A thread shows your latest prompt in one line. Tap it to jump back through earlier prompts, or open the full list."),
        Feature(id: "fonts", glyph: "terminal", title: "Icons in Any Font",
                detail: "Prompt and file icons draw with every terminal font."),
    ]

    @Environment(\.designTokens) private var T
    @Environment(AppearancePreferences.self) private var appearance

    var body: some View {
        VStack(spacing: 18) {
            ViewThatFits(in: .vertical) {
                explanation.fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical) { explanation }
                    .scrollIndicators(.hidden)
                    .scrollDismissesKeyboard(.immediately)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("whats-new-scroll")
            }

            Btn(style: .primary, full: true, action: onDone) {
                Text("Done").frame(minHeight: 24)
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("whats-new-done")
        }
        .padding(isPhone ? 20 : 26)
        .floatingGlass(
            appearance.chromeMaterial, tint: T.sidebarBg, solidFill: T.panelBg,
            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(T.borderStrong, lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("whats-new-card")
    }

    private var explanation: some View {
        VStack(spacing: 16) {
            TesseraLogo(size: 44, color: T.fg)
            Text("What's New in 0.4.2")
                .font(Typography.ui(size: isPhone ? 19 : 22, weight: .semibold))
                .foregroundStyle(T.fg)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("Review what your agents changed, comment on it, and send it back, without leaving the terminal.")
                .tesseraSansScaled(size: 13)
                .foregroundStyle(T.fgMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 13) {
                ForEach(Self.features) { feature in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: feature.glyph)
                            .font(.system(size: 15))
                            .foregroundStyle(T.fgMuted)
                            .frame(width: 20)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(feature.title)
                                .font(Typography.ui(size: 12, weight: .medium))
                                .foregroundStyle(T.fg)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(feature.detail)
                                .tesseraSansScaled(size: 12)
                                .foregroundStyle(T.fgMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("whats-new-row-\(feature.id)")
                }
            }
            // Let this longer hint scroll at accessibility sizes on a short phone.
            Text("Again any time in Settings → About")
                .font(Typography.ui(size: 10))
                .foregroundStyle(T.fgDim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
