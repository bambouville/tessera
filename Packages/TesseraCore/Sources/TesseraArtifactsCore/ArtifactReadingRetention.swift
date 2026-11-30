/// Process-only page admission. Newest shown is last; hiding never counts as
/// showing, and pressure keeps only the page actually on screen.
public struct ArtifactReadingRetention: Equatable, Sendable {
    public static let capacity = 4
    public private(set) var recent: [String] = []
    public private(set) var visible: String?

    public init() {}

    @discardableResult
    public mutating func show(_ id: String?) -> [String] {
        visible = id
        guard let id else { return [] }
        recent.removeAll { $0 == id }
        recent.append(id)
        let evicted = Array(recent.prefix(max(0, recent.count - Self.capacity)))
        recent.removeFirst(evicted.count)
        return evicted
    }

    public mutating func releaseHidden() -> [String] {
        let released = recent.filter { $0 != visible }
        recent.removeAll { $0 != visible }
        return released
    }

    public mutating func remove(_ id: String) {
        recent.removeAll { $0 == id }
        if visible == id { visible = nil }
    }
}
