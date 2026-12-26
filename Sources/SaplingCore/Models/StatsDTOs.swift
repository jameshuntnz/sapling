import Foundation

// What `GET /api/v1/stats` answers with: how finished jobs went over a window.

/// How a set of finished jobs ended.
public struct JobTally: Codable, Sendable, Hashable {
    /// Jobs that passed.
    public var completed: Int
    /// Jobs that failed, whether the build or the node was at fault.
    public var failed: Int
    /// Jobs that were cancelled.
    public var cancelled: Int

    /// Creates a tally.
    public init(completed: Int = 0, failed: Int = 0, cancelled: Int = 0) {
        self.completed = completed
        self.failed = failed
        self.cancelled = cancelled
    }

    /// Every finished job, however it ended.
    public var total: Int { completed + failed + cancelled }

    /// Share of jobs that passed, or `nil` when none passed or failed.
    ///
    /// Cancelled jobs are left out: they say nothing about whether work succeeds.
    public var successRate: Double? {
        let decided = completed + failed
        return decided == 0 ? nil : Double(completed) / Double(decided)
    }

    /// Counts one more job, ignoring any that has not finished.
    public mutating func add(_ status: JobStatus) {
        switch status {
        case .completed: completed += 1
        case .failed: failed += 1
        case .cancelled: cancelled += 1
        case .queued, .provisioning, .running, .cleanup: break
        }
    }

    /// Adds another tally to this one.
    public mutating func add(_ other: JobTally) {
        completed += other.completed
        failed += other.failed
        cancelled += other.cancelled
    }
}

/// The typical and slow ends of a set of durations, in seconds.
public struct DurationSummary: Codable, Sendable, Hashable {
    /// Half took no longer than this.
    public var median: TimeInterval
    /// Nine in ten took no longer than this.
    public var p90: TimeInterval

    /// Summarises durations, or returns `nil` when there are none.
    public init?(_ durations: [TimeInterval]) {
        guard !durations.isEmpty else { return nil }
        let sorted = durations.sorted()
        let middle = sorted.count / 2
        median =
            sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        p90 = sorted[Int((Double(sorted.count) * 0.9).rounded(.up)) - 1]
    }
}

/// Figures for one group of jobs: all of them, a platform, a repository, or
/// one workflow job across its runs.
public struct StatsGroup: Codable, Sendable, Hashable {
    /// Repository, when the group is confined to one.
    public var repo: String?
    /// Platform, when the group is confined to one.
    public var platform: JobPlatform?
    /// Workflow job name, when the group is one job's runs.
    public var name: String?
    /// How the jobs ended.
    public var tally: JobTally
    /// From claiming a job to its end, for jobs that passed or failed.
    public var run: DurationSummary?
    /// From first seeing a job queued to claiming it.
    public var wait: DurationSummary?
    /// From claiming a job to its runner or container starting.
    public var startup: DurationSummary?
    /// Time these jobs held a slot, added together, in seconds.
    public var busySeconds: TimeInterval
    /// The part of `busySeconds` that went on jobs that failed.
    public var failedSeconds: TimeInterval = 0
    /// The most memory any of these jobs' environments held, in bytes.
    public var peakMemoryBytes: Int64?
    /// Memory each of these jobs reserved, when the group is one size.
    public var memoryMB: Int?
    /// Median run in the window before this one.
    public var previousMedianRun: TimeInterval?
    /// Failures since the last pass, when the group is one job's runs.
    public var failingStreak: Int?
    /// When the latest of these jobs finished.
    public var lastFinishedAt: Date?

    /// Creates a group.
    public init(
        repo: String? = nil,
        platform: JobPlatform? = nil,
        name: String? = nil,
        tally: JobTally = JobTally(),
        run: DurationSummary? = nil,
        wait: DurationSummary? = nil,
        startup: DurationSummary? = nil,
        busySeconds: TimeInterval = 0
    ) {
        self.repo = repo
        self.platform = platform
        self.name = name
        self.tally = tally
        self.run = run
        self.wait = wait
        self.startup = startup
        self.busySeconds = busySeconds
    }
}

/// Who a failure belongs to, which decides what to do about it.
public enum FailureCause: String, Codable, Sendable, CaseIterable {
    /// The workflow ran and GitHub recorded a failure.
    case workflow
    /// Something was killed for memory.
    case memory
    /// The node could never have run the job as asked.
    case refused
    /// The node broke: a VM that didn't boot, a restart mid-job, a lost runner.
    case node

    /// Reads the cause out of a failed job's recorded reason.
    ///
    /// - Parameter reason: The job's `exitReason`.
    /// - Returns: The cause. A missing reason counts as the workflow's.
    public static func of(reason: String?) -> FailureCause {
        switch FailureKind.of(reason: reason) {
        case .memoryKill: return .memory
        case .refused: return .refused
        case .build:
            // Outcomes that came from GitHub are recorded starting with its name.
            guard let reason else { return .workflow }
            return reason.hasPrefix("GitHub ") ? .workflow : .node
        }
    }
}

/// How many failures had one cause.
public struct FailureCount: Codable, Sendable, Hashable {
    /// What was at fault.
    public var cause: FailureCause
    /// How many jobs.
    public var count: Int

    /// Creates a count.
    public init(cause: FailureCause, count: Int) {
        self.cause = cause
        self.count = count
    }
}

/// What happened within one stretch of time.
public struct StatsBucket: Codable, Sendable, Hashable {
    /// When the stretch begins.
    public var start: Date
    /// How the jobs that finished in it ended.
    public var tally: JobTally
    /// How long the jobs that finished in it ran, cancelled ones left out.
    public var run = RunningMean()
    /// How long they waited to be claimed.
    public var wait = RunningMean()
    /// Slot time macOS jobs used within the stretch, in seconds.
    public var macOSSeconds: TimeInterval = 0
    /// Slot time Linux jobs used within the stretch, in seconds.
    public var linuxSeconds: TimeInterval = 0

    /// Creates a bucket.
    public init(start: Date, tally: JobTally = JobTally()) {
        self.start = start
        self.tally = tally
    }

    /// Adds another bucket's figures to this one, keeping this one's start.
    public mutating func add(_ other: StatsBucket) {
        tally.add(other.tally)
        run.add(other.run)
        wait.add(other.wait)
        macOSSeconds += other.macOSSeconds
        linuxSeconds += other.linuxSeconds
    }
}

/// Response body for `GET /api/v1/stats`.
public struct StatsResponse: Codable, Sendable {
    /// Start of the window, before which finished jobs are not counted.
    public var since: Date
    /// When this was worked out.
    public var until: Date
    /// Every job in the window.
    public var overall: StatsGroup
    /// Every job in the window of the same length before this one.
    ///
    /// `nil` when that reaches past the history the node keeps, or is empty.
    public var previous: StatsGroup?
    /// How many workflow runs the jobs came from.
    public var workflowRuns: Int
    /// Jobs this node had to start more than once.
    public var restartedJobs: Int
    /// Jobs passed since the last failure.
    public var passingStreak: Int
    /// Time spent with each number of jobs running, in seconds.
    ///
    /// The index is the number of jobs, so the first entry is idle time.
    public var secondsAtOnce: [TimeInterval]
    /// One group per platform that ran anything.
    public var platforms: [StatsGroup]
    /// One group per repository, most time used first.
    public var repos: [StatsGroup]
    /// One group per workflow job, most time used first.
    public var jobs: [StatsGroup]
    /// Failures by cause, most common first.
    public var failures: [FailureCount]
    /// The commonest recorded reasons for failing, most common first.
    public var reasons: [FailureReason]
    /// How many passed or failed jobs ran for each length of time.
    public var runLengths: [RunLengthCount]
    /// The longest run in the window.
    public var longestRun: StatsRecord?
    /// The longest wait in the window.
    public var longestWait: StatsRecord?
    /// One group per amount of memory reserved, smallest first.
    public var memorySizes: [StatsGroup]
    /// One group per image Linux jobs ran in, most time used first.
    public var images: [StatsGroup]
    /// Activity by hour, oldest first, leaving out empty hours.
    ///
    /// Hourly so that a client can add them into days in its own time zone.
    public var hours: [StatsBucket]
}
