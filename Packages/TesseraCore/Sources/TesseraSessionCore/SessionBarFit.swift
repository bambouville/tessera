import Foundation

/// Platform-independent packing of a phone bar. Pinned controls (back, session,
/// agent and files) stay reachable; other controls keep their input order.
/// Widths include hit targets and spacing. The caller reserves the desired
/// session-name width and uses only the pinned budget for portrait phones.
public enum SessionBarFit {
    public struct Control: Codable, Equatable, Sendable {
        public var id: String
        public var width: Double
        public var pinned: Bool
        public init(_ id: String, width: Double, pinned: Bool = false) {
            self.id = id; self.width = width; self.pinned = pinned
        }
    }
    public struct Input: Codable, Sendable {
        public var availableWidth: Double
        public var controls: [Control]
        public var moreWidth: Double
        public init(availableWidth: Double, controls: [Control], moreWidth: Double) {
            self.availableWidth = availableWidth; self.controls = controls; self.moreWidth = moreWidth
        }
    }
    public struct Result: Codable, Equatable, Sendable {
        public var bar: [String]
        public var overflow: [String]
    }
    public static func project(_ input: Input) -> Result {
        func width(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
        let available = width(input.availableWidth)
        if input.controls.reduce(0, { $0 + width($1.width) }) <= available {
            return Result(bar: input.controls.map(\.id), overflow: [])
        }
        var budget = max(0, available - width(input.moreWidth)
            - input.controls.filter(\.pinned).reduce(0, { $0 + width($1.width) }))
        var bar: [String] = [], overflow: [String] = []
        for control in input.controls {
            if control.pinned { bar.append(control.id) }
            else if width(control.width) <= budget {
                bar.append(control.id); budget -= width(control.width)
            } else { overflow.append(control.id) }
        }
        return Result(bar: bar, overflow: overflow)
    }
}
