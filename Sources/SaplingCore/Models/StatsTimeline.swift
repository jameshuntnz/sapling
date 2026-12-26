import Foundation

/// The parts of the stats that depend on when jobs ran, not just how they ended.
enum StatsTimeline {
    /// The stretch of the window a job ran for, or `nil` if it didn't.
    private static func span(of job: Job, since: Date, now: Date) -> (start: Date, end: Date)? {
        guard let startedAt = job.startedAt else { return nil }
        let start = max(startedAt, since)
        let end = min(job.completedAt ?? now, now)
        return end > start ? (start, end) : nil
    }

    /// Time spent with each number of jobs running, indexed by that number.
    static func secondsAtOnce(_ jobs: [Job], since: Date, now: Date) -> [TimeInterval] {
        var changes: [(at: Date, by: Int)] = []
        for job in jobs {
            guard let span = span(of: job, since: since, now: now) else { continue }
            changes.append((span.start, 1))
            changes.append((span.end, -1))
        }
        // Ends sort before starts, so back-to-back jobs don't count as overlapping.
        changes.sort { ($0.at, $0.by) < ($1.at, $1.by) }

        var seconds: [TimeInterval] = [0]
        var running = 0
        var last = since
        for change in changes {
            seconds[running] += change.at.timeIntervalSince(last)
            running += change.by
            last = change.at
            if running == seconds.count { seconds.append(0) }
        }
        seconds[0] += max(0, now.timeIntervalSince(last))
        return seconds
    }

    /// Everything that is charted over time, by hour.
    static func hours(finished: [Job], active: [Job], since: Date, now: Date) -> [StatsBucket] {
        var hours: [Date: StatsBucket] = [:]
        func update(_ date: Date, _ change: (inout StatsBucket) -> Void) {
            let start = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
            change(&hours[start, default: StatsBucket(start: start)])
        }

        for job in finished {
            guard let completedAt = job.completedAt else { continue }
            update(completedAt) { hour in
                hour.tally.add(job.status)
                if job.status != .cancelled, let ran = StatsBuilder.ranFor(job) { hour.run.add(ran) }
                if let waited = StatsBuilder.waitedFor(job) { hour.wait.add(waited) }
            }
        }
        // Slot time is charged to the hours it was used in, not where the job ended.
        for job in finished + active {
            guard let span = span(of: job, since: since, now: now) else { continue }
            var from = span.start
            while from < span.end {
                let nextHour = Date(
                    timeIntervalSince1970: ((from.timeIntervalSince1970 / 3600).rounded(.down) + 1) * 3600)
                let to = min(span.end, nextHour)
                update(from) { hour in
                    switch job.platform {
                    case .macos: hour.macOSSeconds += to.timeIntervalSince(from)
                    case .linux: hour.linuxSeconds += to.timeIntervalSince(from)
                    }
                }
                from = to
            }
        }
        return hours.values.sorted { $0.start < $1.start }
    }
}
