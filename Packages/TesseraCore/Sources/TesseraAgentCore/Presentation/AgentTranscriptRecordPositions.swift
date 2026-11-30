import Foundation

/// Provider order keys, never presentation indices or physical revision offsets.
/// Decimal strings preserve all 64 bits across the JSON ABI.
public struct AgentTranscriptRecordPositions: Equatable, Codable, Sendable {
    public let records: [String: UInt64]
    public let oldest: UInt64
    public let newest: UInt64
    let encodedByteCount: Int

    public init(records: [String: UInt64], oldest: UInt64, newest: UInt64) {
        self.records = records; self.oldest = oldest; self.newest = newest
        encodedByteCount = Self.headerBytes(oldest: oldest, newest: newest)
            + records.reduce(0) { $0 + Self.entryBytes(id: $1.key, position: $1.value) }
            + max(0, records.count - 1)
    }

    // Native readers seed order keys at 1 << 52 and count down into history;
    // zero is not a usable lower bound until history is exhausted. Keep aligned
    // with Tools/AgentHost/src/PageWindow.h:151, CodexReader.cpp:52 and
    // WindowPageReader.cpp:223/:414.
    private static let nativeSourcePrefixes = ["codex-appserver:", "opencode-sqlite:"]

    init?(_ window: AgentIngestionWindow, presented: [AgentProjectionRecord]? = nil) {
        let sources = window.viewport.map(\.source) + [window.head?.source].compactMap { $0 }
        guard !window.hasOlder || !sources.contains(where: { source in
            Self.nativeSourcePrefixes.contains(where: source.hasPrefix)
        }) else { return nil }
        let presented = presented ?? window.presentedRecords
        var records = [String: UInt64](minimumCapacity: presented.count)
        var entryBytes = 0
        for record in presented where records[record.recordID] == nil {
            records[record.recordID] = record.sequence
            entryBytes += Self.entryBytes(id: record.recordID, position: record.sequence)
        }
        self.records = records
        oldest = window.hasOlder ? 0 : presented.first?.sequence ?? 0
        newest = window.head?.records.last?.sequence ?? window.lastRecord?.sequence ?? 0
        encodedByteCount = Self.headerBytes(oldest: oldest, newest: newest) + entryBytes + max(0, records.count - 1)
    }

    // Count the compact JSON budget while constructing the index. Wire
    // encoding still sorts entries, so repeated serializations are stable.
    private static func headerBytes(oldest: UInt64, newest: UInt64) -> Int {
        #"{"records":[],"oldest":"","newest":""}"#.utf8.count + digits(oldest) + digits(newest)
    }

    private static func entryBytes(id: String, position: UInt64) -> Int {
        let escapedIDBytes = id.utf8.reduce(0) { count, byte in
            switch byte {
            case 8, 9, 10, 12, 13, 34, 47, 92: count + 2
            case 0..<32: count + 6
            default: count + 1
            }
        }
        return #"{"id":"","position":""}"#.utf8.count + escapedIDBytes + digits(position)
    }

    private static func digits(_ value: UInt64) -> Int {
        var remaining = value
        var count = 1
        while remaining >= 10 { remaining /= 10; count += 1 }
        return count
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.oldest == rhs.oldest && lhs.newest == rhs.newest && lhs.records == rhs.records
    }

    private enum CodingKeys: String, CodingKey { case records, oldest, newest }
    // IDs are values, not object keys: platform decoders bound key length more
    // tightly than the Core's admitted record IDs.
    private struct Entry: Codable {
        let id: String
        let position: String
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        let entries = records.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value
        }.map { Entry(id: $0.key, position: String($0.value)) }
        try values.encode(entries, forKey: .records)
        try values.encode(String(oldest), forKey: .oldest)
        try values.encode(String(newest), forKey: .newest)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func position(_ text: String) throws -> UInt64 {
            guard let value = UInt64(text), String(value) == text else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid record position"))
            }
            return value
        }
        var decoded: [String: UInt64] = [:]
        for entry in try values.decode([Entry].self, forKey: .records) {
            guard decoded[entry.id] == nil else {
                throw DecodingError.dataCorrupted(.init(codingPath: values.codingPath + [CodingKeys.records],
                    debugDescription: "Duplicate record ID"))
            }
            decoded[entry.id] = try position(entry.position)
        }
        self.init(records: decoded, oldest: try position(values.decode(String.self, forKey: .oldest)),
                  newest: try position(values.decode(String.self, forKey: .newest)))
    }

    /// Synthetic messages and expanded rows inherit the nearest mapped row.
    /// Ties prefer the preceding row. Two linear passes; no search per row.
    public func resolving(_ recordIDs: [String?]) -> [UInt64?] {
        let mapped = recordIDs.map { $0.flatMap { records[$0] } }
        var result = mapped
        var previous: Int?
        var distances = Array(repeating: Int.max, count: mapped.count)
        for index in mapped.indices {
            if mapped[index] != nil { previous = index }
            if let previous { result[index] = mapped[previous]; distances[index] = index - previous }
        }
        var next: Int?
        for index in mapped.indices.reversed() {
            if mapped[index] != nil { next = index }
            if let next, next - index < distances[index] { result[index] = mapped[next] }
        }
        return result
    }
}

/// UIKit-free placement, shared by the indicator and deterministic tests.
public enum AgentTranscriptScrollPosition {
    /// The reading top cannot reach the final row's end: the bottom of the
    /// viewport reaches it first. Converge continuously over the final
    /// viewport instead of snapping to 1 on the last point of scrolling.
    public static func includingTail(_ fraction: Double, distanceToTail: Double, viewportHeight: Double) -> Double {
        guard viewportHeight > 0, viewportHeight.isFinite, distanceToTail.isFinite else { return fraction }
        let approach = min(1, max(0, 1 - distanceToTail / viewportHeight))
        return fraction + (1 - fraction) * approach
    }

    /// The thumb a frame shows as the reader moves `motion` points (positive
    /// toward newer rows) in `direction`, their latest sign of motion. It
    /// heads for `target` but never against that direction, and by at most
    /// what the motion moves along the current row (`slope`, track fraction
    /// per point) plus `catchUp`. A reveal's layout can name the row above
    /// the reader for a frame or two before the keeper compensates it, and a
    /// loaded page can re-resolve rows: both then settle in the reader's
    /// direction instead of jumping back and forth. Without a direction the
    /// thumb drifts toward `target` by `catchUp` at most.
    public static func follow(shown: Double, target: Double, direction: Int, motion: Double, slope: Double,
                              catchUp: Double = 0.0015) -> Double {
        guard shown.isFinite else { return target }
        guard target.isFinite else { return shown }
        let delta = target - shown
        guard direction != 0 else { return shown + min(catchUp, max(-catchUp, delta)) }
        let sign: Double = direction > 0 ? 1 : -1
        guard delta * sign > 0 else { return shown }
        let allowed = abs(motion) * (slope.isFinite ? max(0, slope) : 0) + catchUp
        return shown + sign * min(abs(delta), allowed)
    }

    public static func fraction(position: UInt64, next: UInt64?, rowFraction: Double,
                                oldest: UInt64, newest: UInt64, atLiveTail: Bool = false) -> Double {
        if atLiveTail { return 1 }
        guard newest > oldest else { return 0 }
        // Subtract integers before converting: neighbouring large order keys
        // must not collapse through a Double's 53-bit mantissa.
        let start = min(newest, max(oldest, position))
        let end = min(newest, max(start, next ?? start))
        let part = rowFraction.isFinite ? min(1, max(0, rowFraction)) : 0
        return min(1, max(0, (Double(start - oldest) + Double(end - start) * part) / Double(newest - oldest)))
    }
}
