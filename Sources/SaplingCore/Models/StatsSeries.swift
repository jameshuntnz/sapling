import Foundation

/// Figures a client works out for itself, because they depend on its time zone
/// or follow directly from the others.
extension StatsResponse {
    /// Adds the hours into even steps, including the empty ones, for a chart.
    ///
    /// - Parameters:
    ///   - unit: The size of each step, `.hour` or `.day`.
    ///   - calendar: Decides where a day begins.
    /// - Returns: Steps covering the whole window, oldest first.
    public func series(by unit: Calendar.Component, calendar: Calendar = .current) -> [StatsBucket] {
        var steps: [Date: StatsBucket] = [:]
        for hour in hours {
            guard let start = calendar.dateInterval(of: unit, for: hour.start)?.start else { continue }
            steps[start, default: StatsBucket(start: start)].add(hour)
        }
        var series: [StatsBucket] = []
        var next = calendar.dateInterval(of: unit, for: since)?.start
        while let start = next, start <= until {
            series.append(steps[start] ?? StatsBucket(start: start))
            next = calendar.date(byAdding: unit, value: 1, to: start)
        }
        return series
    }

    /// Finished jobs by weekday and hour of the day.
    ///
    /// - Parameter calendar: Decides the time zone and which day comes first.
    /// - Returns: Seven rows of 24, starting from the calendar's first weekday.
    public func weekdayHours(calendar: Calendar = .current) -> [[Int]] {
        var grid = Array(repeating: Array(repeating: 0, count: 24), count: 7)
        for hour in hours {
            let day = (calendar.component(.weekday, from: hour.start) - calendar.firstWeekday + 7) % 7
            grid[day][calendar.component(.hour, from: hour.start)] += hour.tally.total
        }
        return grid
    }

    /// The most jobs that ran at the same moment.
    public var peakConcurrent: Int { max(0, secondsAtOnce.count - 1) }

    /// Share of the window with at least one job running.
    public var activeShare: Double {
        let window = until.timeIntervalSince(since)
        return window > 0 ? secondsAtOnce.dropFirst().reduce(0, +) / window : 0
    }

    /// Jobs whose latest run failed, longest streak first.
    public var failingNow: [StatsGroup] {
        jobs.filter { ($0.failingStreak ?? 0) > 0 }
            .sorted { ($0.failingStreak ?? 0) > ($1.failingStreak ?? 0) }
    }

    /// Jobs whose typical run changed by a tenth or more, largest change first.
    public var speedChanges: [(group: StatsGroup, change: Double)] {
        jobs.compactMap { group -> (group: StatsGroup, change: Double)? in
            guard let now = group.run?.median, let before = group.previousMedianRun, before > 0 else {
                return nil
            }
            let change = now / before - 1
            return abs(change) >= 0.1 ? (group, change) : nil
        }
        .sorted { abs($0.change) > abs($1.change) }
    }
}

/// The windows a person can pick between.
public enum StatsRange: String, CaseIterable, Sendable {
    /// The last 24 hours, by hour.
    case day
    /// Today and the six days before it.
    case week
    /// Today and the 29 days before it, which is as long as jobs are kept.
    case month

    /// The step a chart of this window uses.
    public var unit: Calendar.Component { self == .day ? .hour : .day }

    /// When the window starts, on a whole step so that no bar is cut short.
    ///
    /// - Parameters:
    ///   - now: The end of the window.
    ///   - calendar: Decides where a day begins.
    /// - Returns: The start of the window.
    public func start(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let steps =
            switch self {
            case .day: 23
            case .week: 6
            case .month: 29
            }
        let current = calendar.dateInterval(of: unit, for: now)?.start ?? now
        return calendar.date(byAdding: unit, value: -steps, to: current) ?? current
    }
}
