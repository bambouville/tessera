import SwiftUI
import UIKit
import TesseraCore

/// The list and its legend share this mapping, including attention precedence.
enum AgentThreadDot {
    enum Motion { case steady, breathing, glow }

    /// Attention changes the tone, never whether a working dot moves.
    static func motion(status: String, reduceMotion: Bool = false, motionSuppressed: Bool = false) -> Motion {
        guard status == "working" else { return .steady }
        return reduceMotion || motionSuppressed ? .glow : .breathing
    }

    static func tone(status: String, attention: String) -> String {
        if attention == "needsYou" || status == "waitingForInput" { return "amber" }
        return status == "working" || status == "finished" ? "green" : "faint"
    }

    static func accessibilityStatus(status: TesseraCore.AgentStatus, attention: AgentAttention) -> String {
        let statusText = AgentThreadTitleStatus.resolve(program: nil, enabled: false, status: status, attention: .none).text
        if attention == .needsYou, status != .waitingForInput {
            return [statusText, ProgramStatusWords.blocked(nil)].joined(separator: ", ")
        }
        if attention == .unreadCompletion {
            return [statusText, String(localized: "Unread")].joined(separator: ", ")
        }
        return statusText
    }

    static func color(_ tone: String, _ T: DesignTokens) -> Color {
        switch tone {
        case "amber": T.amber
        case "green": T.green
        default: T.fgFaint
        }
    }
}

/// Rows, candidates, titles and legend swatches use the same fixed-size layer.
/// Core Animation changes only opacity; SwiftUI never publishes animation frames.
struct AgentThreadStatusDot: View {
    let color: Color
    let status: String
    var size: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        AgentThreadDotLayer(color: UIColor(color), motion: AgentThreadDot.motion(status: status,
            reduceMotion: reduceMotion, motionSuppressed: ContinuousMotion.isSuppressed))
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct AgentThreadDotLayer: UIViewRepresentable {
    let color: UIColor
    let motion: AgentThreadDot.Motion
    func makeUIView(context: Context) -> AgentThreadDotLayerView { AgentThreadDotLayerView(frame: .zero) }
    func updateUIView(_ view: AgentThreadDotLayerView, context: Context) {
        view.configure(color: color, motion: motion)
    }
    static func dismantleUIView(_ view: AgentThreadDotLayerView, coordinator: ()) {
        view.setOpacityPulseEnabled(false)
    }
}

final class AgentThreadDotLayerView: OpacityPulseView {
    init(frame: CGRect) {
        super.init(frame: frame, pulseKey: "thread-working")
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.cornerRadius = 3.5
        layer.shadowOffset = .zero
        layer.shadowRadius = 4
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width / 2
    }

    func configure(color: UIColor, motion: AgentThreadDot.Motion) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = color.cgColor
        layer.shadowColor = color.cgColor
        layer.shadowOpacity = motion == .glow ? 0.6 : 0
        layer.opacity = 1
        CATransaction.commit()
        setOpacityPulseEnabled(motion == .breathing)
    }
}

enum AgentStatusLegend {
    enum Section: CaseIterable, Hashable { case dots, pane, counts
        var title: String {
            switch self {
            case .dots: String(localized: "Thread Dots")
            case .pane: String(localized: "Pane Glyph")
            case .counts: String(localized: "Other Panes")
            }
        }
    }
    struct Entry: Identifiable {
        let id: String
        let section: Section
        let words: String
        let tone: String
        let input: PaneThreadChip.Input
        var breathes = false
        var countKind: String? = nil
    }
    // Each swatch has a real projection input, checked against the production mapping.
    static var entries: [Entry] { [
        .init(id: "dot-working", section: .dots, words: String(localized: "Working · blinks"), tone: "green", input: .init(status: "working"), breathes: true),
        .init(id: "dot-finished", section: .dots, words: String(localized: "Finished"), tone: "green", input: .init(status: "finished")),
        .init(id: "dot-waiting", section: .dots, words: String(localized: "Needs you / waiting for input"), tone: "amber", input: .init(status: "waitingForInput")),
        .init(id: "dot-idle", section: .dots, words: String(localized: "Idle / not running"), tone: "faint", input: .init(status: "unavailable")),
        .init(id: "pane-working", section: .pane, words: String(localized: "Working"), tone: "green", input: .init(status: "working")),
        .init(id: "pane-finished", section: .pane, words: String(localized: "Finished"), tone: "green", input: .init(status: "finished")),
        .init(id: "pane-waiting", section: .pane, words: String(localized: "Needs you"), tone: "amber", input: .init(status: "waitingForInput")),
        .init(id: "pane-other", section: .pane, words: String(localized: "Another agent waiting"), tone: "amber", input: .init(status: "idle", agentWaiting: 1, waiting: 1)),
        .init(id: "pane-failed", section: .pane, words: String(localized: "Failed"), tone: "red", input: .init(status: "unavailable", lifecycleEvents: ["StopFailure"])),
        .init(id: "pane-idle", section: .pane, words: String(localized: "Idle"), tone: "neutral", input: .init(status: "idle")),
        .init(id: "count-waiting", section: .counts, words: String(localized: "N waiting"), tone: "amber", input: .init(waiting: 1), countKind: "waiting"),
        .init(id: "count-failed", section: .counts, words: String(localized: "N failed"), tone: "red", input: .init(failed: 1), countKind: "failed"),
        .init(id: "count-finished", section: .counts, words: String(localized: "N finished"), tone: "green", input: .init(finished: 1), countKind: "finished"),
    ] }
}

/// One action in the threads header: a plain monochrome glyph with a full
/// touch target, the same for every button in the row.
struct AgentHeaderGlyph: View {
    @Environment(\.designTokens) private var T
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(ChromeStrip.glyphFont)
            .foregroundStyle(T.fgMuted)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct AgentStatusHelpButton: View {
    let compact: Bool
    @State private var shown = false
    var body: some View {
        Button { shown = true } label: { AgentHeaderGlyph(symbol: "questionmark.circle") }
        .buttonStyle(.plain)
        .accessibilityLabel("Agent Status Colours")
        .accessibilityIdentifier("agent-status-help")
        .popover(isPresented: $shown, arrowEdge: .top) {
            AgentStatusLegendView()
                .frame(idealWidth: 360, maxWidth: compact ? .infinity : 400, idealHeight: 620)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.large])
        }
    }
}

struct AgentStatusLegendView: View {
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.designTokens) private var T
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(AgentStatusLegend.Section.allCases, id: \.self) { section in
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: section.title).font(.headline)
                        ForEach(AgentStatusLegend.entries.filter { $0.section == section }) { entry in
                            HStack(alignment: .center, spacing: 12) {
                                swatch(entry).frame(width: 24, height: 24).accessibilityHidden(true)
                                Text(verbatim: entry.words).fixedSize(horizontal: false, vertical: true)
                            }.accessibilityElement(children: .combine)
                        }
                    }
                }
                Text("A working dot blinks, even when amber. With reduce motion, it glows.")
                Text("The working pane glyph breathes; with reduce motion, ••• appears below it.")
                Text("Compact layouts hide other-pane counts. Only this agent sets the glyph colour.")
                    .accessibilityIdentifier("agent-status-legend-footer")
            }
            .font(.subheadline)
            .foregroundStyle(T.fg)
            .padding(20)
        }
        .modifier(NativeSheetChrome(title: Text("Agent Status Colours"), onClose: { dismiss() }))
        .chromePresentationBackground((appearance?.chromeMaterial ?? .highestSupported), solidFill: T.chromeSolidBg)
        .presentationCornerRadius(12)
        .chromeBorder((appearance?.chromeMaterial ?? .highestSupported), color: T.border,
                      in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityIdentifier("agent-status-legend")
        .stackBoundary()
    }

    @ViewBuilder private func swatch(_ entry: AgentStatusLegend.Entry) -> some View {
        if entry.section == .dots {
            AgentThreadStatusDot(color: AgentThreadDot.color(entry.tone, T), status: entry.input.status ?? "idle")
        } else if let kind = entry.countKind {
            Image(systemName: PaneThreadCountGlyphs.symbol(kind))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(PaneThreadGlyph.toneColor(entry.tone, T))
        } else {
            let chip = PaneThreadChip.project(entry.input)
            PaneThreadGlyph(state: chip.state ?? "idle", provider: "", T: T, glyphTone: entry.tone,
                breathes: chip.breathes && !reduceMotion, workingMark: chip.state == "working" && reduceMotion, accessible: false)
                .frame(width: 20, height: 20)
        }
    }
}

/// Localized pieces are supplied by the glyph; no provider name is translated.
enum PaneThreadTooltipText {
    static func build(provider: String, stateWords: String?, countSummary: String, chord: String?, focused: Bool) -> String? {
        guard let stateWords else { return nil }
        var lines = ["\(provider) · \(stateWords)"]
        if !countSummary.isEmpty { lines.append(countSummary) }
        if focused, let chord, !chord.isEmpty { lines.append(String(localized: "\(chord) opens its thread")) }
        return lines.joined(separator: "\n")
    }
}
