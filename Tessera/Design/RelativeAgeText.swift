import Foundation
import Observation
import SwiftUI

/// A relative age ("2 min, 5 sec"), as `Text(date, style: .relative)` shows
/// it, on a shared clock that ticks once a second while any age is shown.
///
/// `Text(date, style: .relative)` reads SwiftUI's frame clock. Every frame
/// of any scroll or animation in its window re-dirties the label and every
/// layout that sizes or places beside it. An Agent Center list of working
/// threads beside a long transcript then re-checked the whole transcript on
/// each scroll frame. This label changes at most once a second.
struct RelativeAgeText: View {
    let date: Date

    var body: some View {
        let clock = RelativeAgeClock.shared
        let parts = clock.parts(for: date)
        Text(verbatim: parts.short)
            .accessibilityLabel(Text(verbatim: parts.spoken))
            .onAppear { clock.attach() }
            .onDisappear { clock.detach() }
    }
}

@MainActor
@Observable
final class RelativeAgeClock {
    static let shared = RelativeAgeClock()

    private(set) var now = Date()
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private let short = RelativeAgeClock.formatter(.short)
    @ObservationIgnored private let spoken = RelativeAgeClock.formatter(.full)

    func parts(for date: Date) -> (short: String, spoken: String) {
        let seconds = abs(now.timeIntervalSince(date)).rounded(.down)
        return (short.string(from: seconds) ?? "", spoken.string(from: seconds) ?? "")
    }

    func attach() {
        viewers += 1
        guard ticker == nil else { return }
        now = Date()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.now = Date()
            }
        }
    }

    func detach() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        ticker?.cancel()
        ticker = nil
    }

    private static func formatter(_ style: DateComponentsFormatter.UnitsStyle) -> DateComponentsFormatter {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = style
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = [.year, .month, .weekOfMonth, .day, .hour, .minute, .second]
        return formatter
    }
}
