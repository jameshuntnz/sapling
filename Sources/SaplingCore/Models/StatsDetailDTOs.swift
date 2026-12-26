import Foundation

// The smaller pieces `StatsResponse` is made of.

/// A mean that can be added to, so hours can be combined into days.
public struct RunningMean: Codable, Sendable, Hashable {
    /// The durations added together, in seconds.
    public var total: TimeInterval = 0
    /// How many there were.
    public var count = 0

    /// Creates a mean of nothing.
    public init() {}

    /// The mean, or `nil` when there is nothing to average.
    public var mean: TimeInterval? { count == 0 ? nil : total / Double(count) }

    /// Adds one duration.
    public mutating func add(_ duration: TimeInterval) {
        total += duration
        count += 1
    }

    /// Adds everything in another mean.
    public mutating func add(_ other: RunningMean) {
        total += other.total
        count += other.count
    }
}

/// A recorded failure reason and how often it came up.
public struct FailureReason: Codable, Sendable, Hashable {
    /// The reason as the node recorded it.
    public var reason: String
    /// How many jobs.
    public var count: Int
    /// When it last happened.
    public var lastAt: Date

    /// Creates a reason.
    public init(reason: String, count: Int, lastAt: Date) {
        self.reason = reason
        self.count = count
        self.lastAt = lastAt
    }
}

/// How many jobs ran for less than a limit and at least the limit before it.
public struct RunLengthCount: Codable, Sendable, Hashable {
    /// The limit in seconds, or `nil` for the last group, which has none.
    public var under: TimeInterval?
    /// How many jobs.
    public var count: Int

    /// Creates a count.
    public init(under: TimeInterval?, count: Int) {
        self.under = under
        self.count = count
    }
}

/// The one job that holds a record.
public struct StatsRecord: Codable, Sendable, Hashable {
    /// The job's id, for opening it.
    public var jobID: String
    /// Its name from the workflow file.
    public var name: String
    /// The record itself, in seconds.
    public var seconds: TimeInterval

    /// Creates a record.
    public init(jobID: String, name: String, seconds: TimeInterval) {
        self.jobID = jobID
        self.name = name
        self.seconds = seconds
    }
}
