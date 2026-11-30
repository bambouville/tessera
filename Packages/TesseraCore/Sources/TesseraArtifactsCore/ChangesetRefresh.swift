import Foundation

public struct ReviewFileFingerprint: Codable, Equatable, Sendable {
    public var path: ReviewBytes
    /// Include per-path status (XY, submodule state, original path), numstat,
    /// and hash-object output. A stat/line-count-only signature is insufficient.
    public var signature: String
    public init(path: ReviewBytes, signature: String) { self.path = path; self.signature = signature }
}
public struct ReviewFingerprint: Codable, Equatable, Sendable {
    /// Worktree + mode + pinned HEAD and compare-base/branch object IDs. Change
    /// this when switching compare targets; committed mode never reads WC bytes.
    public var scope: String
    public var metadata: String
    public var files: [ReviewFileFingerprint]
    public var complete: Bool
    public init(scope: String, metadata: String, files: [ReviewFileFingerprint], complete: Bool = true) {
        self.scope = scope; self.metadata = metadata; self.files = files; self.complete = complete
    }
}
public struct ReviewRefreshState: Codable, Equatable, Sendable {
    public var fingerprint: ReviewFingerprint?
    public var nextPollMillis: Int64
    public var failures: Int
    public var wasVisible: Bool
    public init() { fingerprint = nil; nextPollMillis = 0; failures = 0; wasVisible = false }
}
public struct ReviewRefreshDecision: Codable, Equatable, Sendable {
    public var state: ReviewRefreshState
    public var probeMetadata: Bool
    public var probeContents: Bool
    public var fetchPaths: [ReviewBytes]
    public var removedPaths: [ReviewBytes]
    public var retry: Bool
    public var delayMillis: Int64
}
public enum ReviewRefreshPolicy {
    /// App schedules the returned delay. First run and foreground resume probe
    /// immediately; hidden tabs poll at 30s, visible at 1.5s. Failures retain the
    /// old snapshot and back off up to 60s. The app must discard stale responses
    /// when its scope/generation changes, and publish only a complete refresh.
    public static func decide(state: ReviewRefreshState, nowMillis: Int64, visible: Bool,
                              observed: ReviewFingerprint? = nil, failed: Bool = false) -> ReviewRefreshDecision {
        var next = state
        let interval: Int64 = visible ? 1_500 : 30_000
        func scheduled(_ delay: Int64) -> Int64 { nowMillis > Int64.max - delay ? Int64.max : nowMillis + delay }
        var decision = ReviewRefreshDecision(state: state, probeMetadata: false, probeContents: false,
                                             fetchPaths: [], removedPaths: [], retry: false, delayMillis: interval)
        if failed || observed?.complete == false {
            next.failures = min(5, max(0, state.failures)) + 1
            let delay = min(60_000, interval * Int64(1 << next.failures))
            next.nextPollMillis = scheduled(delay); next.wasVisible = visible
            decision.retry = true; decision.delayMillis = delay
        } else if let observed {
            let previous = state.fingerprint
            var old: [ReviewBytes: String] = [:]
            for entry in previous?.files ?? [] { old[entry.path] = entry.signature }
            let scopeChanged = previous?.scope != observed.scope
            var seen = Set<ReviewBytes>()
            for entry in observed.files where seen.insert(entry.path).inserted {
                if scopeChanged || old[entry.path] != entry.signature { decision.fetchPaths.append(entry.path) }
                old.removeValue(forKey: entry.path)
            }
            decision.removedPaths = old.keys.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
            next.fingerprint = observed; next.failures = 0; next.wasVisible = visible
            next.nextPollMillis = scheduled(interval)
        } else {
            let resumed = visible && !state.wasVisible
            let due = resumed || nowMillis >= state.nextPollMillis
            decision.probeMetadata = due
            // Exact refreshes hash changed/untracked bytes. Readers may skip
            // a settled timer tick using a separate advisory metadata stamp.
            decision.probeContents = due
            if due { next.nextPollMillis = scheduled(interval) }
            next.wasVisible = visible
            let remaining = next.nextPollMillis.subtractingReportingOverflow(nowMillis)
            decision.delayMillis = next.nextPollMillis <= nowMillis ? 0 : (remaining.overflow ? Int64.max : remaining.partialValue)
        }
        decision.state = next; return decision
    }
    /// Probe before and after fetching files. A concurrent edit/commit causes
    /// retry instead of publishing mixed snapshots or sending stale context.
    public static func accepts(before: ReviewFingerprint, after: ReviewFingerprint) -> Bool {
        before.complete && after.complete && before == after
    }
    public static func fingerprint(scope: String, status: Data, numstat: Data, files: [ReviewFileFingerprint], complete: Bool) -> ReviewFingerprint {
        ReviewFingerprint(scope: scope, metadata: ReviewIdentity.key([status, numstat]), files: files, complete: complete)
    }
    public static func fileFingerprint(path: ReviewBytes, status: Data, numstat: Data, contentHash: Data) -> ReviewFileFingerprint {
        ReviewFileFingerprint(path: path, signature: ReviewIdentity.key([status, numstat, contentHash]))
    }
}
