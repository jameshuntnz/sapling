import Foundation
import SaplingAgent
import SaplingCore

/// How finished jobs went, from the job history the store keeps.
extension ControlPlane {
    /// The window used when a client doesn't give one: the last seven days.
    static let defaultStatsWindow: TimeInterval = 7 * 86400

    func stats(since: Date?) async throws -> StatsResponse {
        let now = Date()
        let since = since ?? now.addingTimeInterval(-Self.defaultStatsWindow)
        let previous = since.addingTimeInterval(-now.timeIntervalSince(since))
        // A comparison with days already pruned would show growth that isn't there.
        let kept = now.addingTimeInterval(-NodeAgent.jobRetention)
        let previousSince = previous < since && previous >= kept ? previous : nil
        let from = previousSince ?? since
        return StatsBuilder.summarize(
            jobs: try await store.jobsForStats(since: from),
            // A day earlier, for jobs that started before the window and ended in it.
            runnerStarts: try await store.runnerStarts(since: from.addingTimeInterval(-86400)),
            starts: try await store.jobStarts(since: since),
            previousSince: previousSince,
            since: since,
            now: now)
    }
}
