import Foundation

/// Native readers may renumber an unchanged conversation on bootstrap.
/// Only shared record identities establish comparable positions.
public enum AgentTranscriptOrderSpace: Equatable, Sendable {
    case unknown
    case shift(subtract: Bool, magnitude: UInt64)

    public static func between(previous: [AgentProjectionRecord], incoming: [AgentProjectionRecord]) -> Self {
        between(previous: Dictionary(previous.map { ($0.recordID, $0.sequence) }, uniquingKeysWith: { _, last in last }), incoming: incoming)
    }

    public static func between(previous: [String: UInt64], incoming: [AgentProjectionRecord]) -> Self {
        var relation: Self?
        for record in incoming {
            guard let old = previous[record.recordID] else { continue }
            let next = record.sequence
            let shift = Self.shift(subtract: next < old, magnitude: next < old ? old - next : next - old)
            if let relation, relation != shift { return .unknown }
            relation = shift
        }
        return relation ?? .unknown
    }

    public func translate(_ order: UInt64) -> UInt64? {
        guard case .shift(let subtract, let magnitude) = self else { return nil }
        let result = subtract ? order.subtractingReportingOverflow(magnitude) : order.addingReportingOverflow(magnitude)
        return result.overflow ? nil : result.partialValue
    }
}

/// Position metadata travels with the presented rows, including across an
/// interrupted restore. It contains no message bodies or refill target.
public struct AgentTranscriptPositions: Sendable {
    public private(set) var source: String?
    private var segments: [String: [AgentProjectionRecordPosition]] = [:]
    private var bridge: [AgentProjectionRecordPosition] = []

    public init() {}
    public func position(of id: String) -> UInt64? {
        for records in segments.values {
            if let record = records.first(where: { $0.id == id }) { return record.order }
        }
        return bridge.first(where: { $0.id == id })?.order
    }

    public func orderSpace(for page: AgentProjectionPage) -> AgentTranscriptOrderSpace {
        var previous: [String: UInt64] = [:]
        for records in segments.values { for record in records { previous[record.id] = record.order } }
        for record in bridge { previous[record.id] = record.order }
        return .between(previous: previous, incoming: page.records)
    }

    public mutating func observe(_ page: AgentProjectionPage, window: AgentIngestionWindowSnapshot) {
        guard let transaction = page.ingestion?.window else { return }
        if source != page.sourceIdentity || transaction.lane == .bootstrap { segments.removeAll(); bridge.removeAll() }
        source = page.sourceIdentity
        let originals = segments
        for partition in transaction.partitions {
            if let records = originals[partition.original] {
                segments[partition.id] = Array(records.dropFirst(partition.offset).prefix(partition.count))
            }
        }
        if let id = transaction.segmentID {
            segments[id] = page.records.map { .init(id: $0.recordID, order: $0.sequence) }
        }
        var retained = Set(window.viewportSegmentIDs)
        if let head = window.headSegmentID { retained.insert(head) }
        if window.bridgesToHead == true,
           let lower = segments.filter({ $0.key != window.headSegmentID && retained.contains($0.key) }).values.compactMap(\.last?.order).max(),
           let head = window.headSegmentID, let upper = segments[head]?.first?.order {
            let dropped = segments.filter { !retained.contains($0.key) }.values.flatMap { $0 }
            var seen = Set<String>()
            bridge = Array((bridge + dropped).filter { $0.order > lower && $0.order < upper && seen.insert($0.id).inserted }
                .sorted { $0.order < $1.order }.suffix(AgentIngestionWindowCapacity.recordsPerSegment))
        } else { bridge.removeAll() }
        segments = segments.filter { retained.contains($0.key) }
    }
}

private struct AgentProjectionRecordPosition: Sendable {
    let id: String
    let order: UInt64
}

/// Twin: android/feature-agent-center/.../AgentTranscriptReplacement.kt.
/// One hold's bounded, monotone refill. No target survives its owner.
public struct AgentTranscriptReplacement: Sendable {
    public static let deadlineMilliseconds: UInt64 = 8_000
    public enum Step: String, Equatable, Sendable { case hold, before, release }
    public let source: String
    public let first: UInt64
    public let last: UInt64
    public let pageBudget: Int
    public private(set) var pages = 0
    public private(set) var step: Step = .hold
    private let firstRecordID: String?
    private var comparableFirst: UInt64?
    private var comparableLast: UInt64?
    private var segments: [String: (first: UInt64, last: UInt64, containsFirst: Bool)] = [:]

    public init(source: String, first: UInt64, last: UInt64, pageBudget: Int, firstRecordID: String? = nil) {
        self.source = source; self.first = first; self.last = last
        self.pageBudget = max(1, pageBudget)
        self.firstRecordID = firstRecordID
    }

    public mutating func observe(_ page: AgentProjectionPage, window: AgentIngestionWindowSnapshot, previous: AgentTranscriptPositions) {
        guard let transaction = page.ingestion?.window else { step = .release; return }
        observe(source: page.sourceIdentity, lane: transaction.lane.rawValue, segment: transaction.segmentID,
            first: page.records.first?.sequence, last: page.records.last?.sequence,
            retained: window.viewportSegmentIDs, hasOlder: window.hasOlder, hasNewer: window.hasNewer,
            atLiveHead: window.atLiveHead, orderSpace: transaction.lane == .bootstrap ? previous.orderSpace(for: page) : .unknown,
            recordIDs: page.records.map(\.recordID))
    }

    /// A follower's bootstrap already covers its upper edge, or never will.
    /// Native reader-place seeks retain their original, separate hold.
    public mutating func observe(source: String, lane: String, segment: String?, first: UInt64?, last: UInt64?,
                                 retained: [String], hasOlder: Bool, hasNewer: Bool, atLiveHead: Bool,
                                 orderSpace: AgentTranscriptOrderSpace = .unknown, recordIDs: [String] = []) {
        guard step != .release else { return }
        guard source == self.source, lane == "bootstrap" || lane == "before" else { step = .release; return }
        if lane == "bootstrap" {
            segments.removeAll()
            comparableFirst = orderSpace.translate(self.first)
            comparableLast = orderSpace.translate(self.last)
            // Overflow is incomparable too; never use one translated edge alone.
            if comparableFirst == nil || comparableLast == nil { comparableFirst = nil; comparableLast = nil }
        }
        pages += 1
        if let segment, let first, let last { segments[segment] = (first, last, firstRecordID.map { recordIDs.contains($0) } == true) }
        let ids = Set(retained)
        segments = segments.filter { ids.contains($0.key) }
        let lower = comparableFirst.map { bound in segments.values.contains { $0.first <= bound } } == true
            || segments.values.contains { $0.containsFirst } || !hasOlder
        let upper = comparableLast.map { bound in segments.values.contains { $0.last >= bound } } == true || atLiveHead && !hasNewer
        if lower || !upper || pages >= pageBudget || retained.count >= pageBudget { step = .release }
        else { step = .before }
    }
}
