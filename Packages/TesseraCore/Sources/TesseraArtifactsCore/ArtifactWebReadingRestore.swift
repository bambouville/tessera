/// Twin: Android ArtifactWebReadingRestore; keep its decision vectors identical.
public enum ArtifactWebReadingRestore {
    public enum Decision: Equatable, Sendable { case restore, wait, cancel, clamp }

    public static func decide(remembered: Double, current: Double, atLoad: Double,
                              maximum: Double, tracking: Bool, addressMatches: Bool,
                              remaining: Int, committed: Bool = true, completed: Bool = true,
                              horizontalMoved: Bool = false) -> Decision {
        if tracking || (committed && !addressMatches)
            || (completed && (current != atLoad || horizontalMoved)) { return .cancel }
        if !completed { return .wait }
        if max(0, maximum) >= remembered { return .restore }
        return remaining > 0 ? .wait : .clamp
    }
}
