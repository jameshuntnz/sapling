import Foundation

/// Works out `StatsResponse` from job records.
public enum StatsBuilder {
    /// The most workflow jobs listed, so a node with many can't grow the reply
    /// without limit.
    static let maxJobGroups = 200
    static let maxReasons = 8
    /// Fewest runs on each side before a job's speed is compared.
    static let minimumRunsToCompare = 3

    /// Summarises jobs over a window.
    ///
    /// - Parameters:
    ///   - jobs: Finished jobs, and any still running, which count only
    ///     towards how busy the node was.
    ///   - runnerStarts: When each job's runner or container started, by job id.
    ///   - starts: How many times the node started each job, by job id.
    ///   - previousSince: Start of the window to compare with, which ends at
    ///     `since`. `nil` compares with nothing.
    ///   - since: Start of the window.
    ///   - now: End of the window.
    /// - Returns: The summary.
    public static func summarize(
        jobs: [Job], runnerStarts: [String: Date] = [:], starts: [String: Int] = [:],
        previousSince: Date? = nil, since: Date, now: Date = Date()
    ) -> StatsResponse {
        let finished = self.finished(jobs, from: since, to: now)
        let earlier = previousSince.map { self.finished(jobs, from: $0, to: since) } ?? []
        func groups<Key: Hashable>(
            by key: (Job) -> Key?, label: (inout StatsGroup, Key) -> Void
        ) -> [StatsGroup] {
            Dictionary(grouping: finished, by: key).compactMap { value, jobs in
                guard let value else { return nil }
                var stats = summary(of: jobs, runnerStarts: runnerStarts)
                label(&stats, value)
                return stats
            }
        }

        let active = jobs.filter { $0.status.occupiesSlot }
        return StatsResponse(
            since: since,
            until: now,
            overall: summary(of: finished, runnerStarts: runnerStarts),
            previous: earlier.isEmpty ? nil : summary(of: earlier, runnerStarts: runnerStarts),
            workflowRuns: Set(finished.compactMap(\.workflowRunID)).count,
            restartedJobs: finished.count { (starts[$0.id] ?? 0) > 1 },
            passingStreak: streak(of: .completed, in: finished),
            secondsAtOnce: StatsTimeline.secondsAtOnce(finished + active, since: since, now: now),
            platforms: groups(by: \.platform) { $0.platform = $1 }
                .sorted { $0.platform == .macos && $1.platform != .macos },
            repos: ranked(groups(by: \.repo) { $0.repo = $1 }),
            jobs: Array(
                ranked(jobGroups(finished, earlier: earlier, runnerStarts: runnerStarts)).prefix(maxJobGroups)
            ),
            failures: failures(in: finished),
            reasons: reasons(in: finished),
            runLengths: runLengths(of: finished),
            longestRun: record(in: finished) { $0.status == .cancelled ? nil : ranFor($0) },
            longestWait: record(in: finished, waitedFor),
            memorySizes: groups(by: \.memoryMB) { $0.memoryMB = $1 }
                .sorted { ($0.memoryMB ?? 0) < ($1.memoryMB ?? 0) },
            images: ranked(groups(by: \.imageRef) { $0.name = $1 }),
            hours: StatsTimeline.hours(finished: finished, active: active, since: since, now: now))
    }

    private static func finished(_ jobs: [Job], from: Date, to: Date) -> [Job] {
        jobs.filter { job in
            guard job.status.isTerminal, let completedAt = job.completedAt else { return false }
            return completedAt >= from && completedAt < to
        }
    }

    /// How long a job held its slot, or `nil` if it was refused or cancelled
    /// before it started.
    static func ranFor(_ job: Job) -> TimeInterval? {
        guard let startedAt = job.startedAt, let completedAt = job.completedAt else { return nil }
        return max(0, completedAt.timeIntervalSince(startedAt))
    }

    static func waitedFor(_ job: Job) -> TimeInterval? {
        guard let startedAt = job.startedAt, let queuedAt = job.queuedAt else { return nil }
        return max(0, startedAt.timeIntervalSince(queuedAt))
    }

    private static func summary(of jobs: [Job], runnerStarts: [String: Date]) -> StatsGroup {
        var stats = StatsGroup()
        var runs: [TimeInterval] = []
        var startups: [TimeInterval] = []
        for job in jobs {
            stats.tally.add(job.status)
            guard let ran = ranFor(job), let startedAt = job.startedAt else { continue }
            stats.busySeconds += ran
            if job.status == .failed { stats.failedSeconds += ran }
            if job.status != .cancelled { runs.append(ran) }
            // An earlier start belongs to an attempt that was requeued.
            if let runnerStart = runnerStarts[job.id], runnerStart >= startedAt {
                startups.append(runnerStart.timeIntervalSince(startedAt))
            }
        }
        stats.run = DurationSummary(runs)
        stats.wait = DurationSummary(jobs.compactMap(waitedFor))
        stats.startup = DurationSummary(startups)
        stats.peakMemoryBytes = jobs.compactMap(\.peakMemoryBytes).max()
        stats.lastFinishedAt = jobs.compactMap(\.completedAt).max()
        return stats
    }

    private struct JobKey: Hashable {
        let repo: String
        let name: String

        init(_ job: Job) {
            repo = job.repo
            name = job.name ?? "unnamed"
        }
    }

    private static func jobGroups(
        _ jobs: [Job], earlier: [Job], runnerStarts: [String: Date]
    ) -> [StatsGroup] {
        let before = Dictionary(grouping: earlier, by: JobKey.init)
        return Dictionary(grouping: jobs, by: JobKey.init).map { key, jobs in
            var stats = summary(of: jobs, runnerStarts: runnerStarts)
            stats.repo = key.repo
            stats.name = key.name
            stats.platform = jobs.first?.platform
            stats.failingStreak = streak(of: .failed, in: jobs)

            func runs(_ jobs: [Job]) -> [TimeInterval] {
                jobs.filter { $0.status != .cancelled }.compactMap(ranFor)
            }
            let previousRuns = runs(before[key] ?? [])
            if min(previousRuns.count, runs(jobs).count) >= minimumRunsToCompare {
                stats.previousMedianRun = DurationSummary(previousRuns)?.median
            }
            return stats
        }
    }

    /// How many of the latest jobs ended this way in a row, skipping cancelled ones.
    private static func streak(of status: JobStatus, in jobs: [Job]) -> Int {
        jobs.filter { $0.status != .cancelled }
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
            .prefix { $0.status == status }
            .count
    }

    /// Most time used first, then by name so that ties don't reorder.
    private static func ranked(_ groups: [StatsGroup]) -> [StatsGroup] {
        groups.sorted {
            if $0.busySeconds != $1.busySeconds { return $0.busySeconds > $1.busySeconds }
            return ($0.repo ?? "", $0.name ?? "") < ($1.repo ?? "", $1.name ?? "")
        }
    }

    private static func failures(in jobs: [Job]) -> [FailureCount] {
        let causes = jobs.filter { $0.status == .failed }.map { FailureCause.of(reason: $0.exitReason) }
        return FailureCause.allCases
            .map { cause in FailureCount(cause: cause, count: causes.count { $0 == cause }) }
            .filter { $0.count > 0 }
            .sorted { $0.count > $1.count }
    }

    private static func reasons(in jobs: [Job]) -> [FailureReason] {
        let failed = jobs.filter { $0.status == .failed }
        let reasons = Dictionary(grouping: failed) { $0.exitReason ?? "no reason recorded" }
            .map { reason, jobs in
                FailureReason(
                    // A reason can quote a whole error page.
                    reason: String(reason.prefix(300)), count: jobs.count,
                    lastAt: jobs.compactMap(\.completedAt).max() ?? .distantPast)
            }
            .sorted { ($0.count, $0.lastAt) > ($1.count, $1.lastAt) }
        return Array(reasons.prefix(maxReasons))
    }

    private static func runLengths(of jobs: [Job]) -> [RunLengthCount] {
        let runs = jobs.filter { $0.status != .cancelled }.compactMap(ranFor)
        let limits: [TimeInterval] = [60, 180, 300, 600, 1200, 1800, 3600, .infinity]
        var floor: TimeInterval = 0
        return limits.map { limit in
            defer { floor = limit }
            return RunLengthCount(
                under: limit.isFinite ? limit : nil, count: runs.count { $0 >= floor && $0 < limit })
        }
    }

    private static func record(in jobs: [Job], _ measure: (Job) -> TimeInterval?) -> StatsRecord? {
        jobs.compactMap { job in
            measure(job).map { StatsRecord(jobID: job.id, name: job.name ?? "unnamed", seconds: $0) }
        }
        .max { $0.seconds < $1.seconds }
    }
}
