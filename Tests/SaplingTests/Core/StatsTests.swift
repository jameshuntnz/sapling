import Foundation
import Testing

@testable import SaplingCore

@Suite("Stats")
struct StatsTests {
    /// Midday UTC on 27 December 2026.
    let now = Date(timeIntervalSince1970: 1_798_372_800)

    /// A job that started `start` minutes before now and ran for `minutes`.
    func job(
        _ id: String, status: JobStatus = .completed, platform: JobPlatform = .macos,
        repo: String = "acme/widgets", name: String = "build", start: Double, minutes: Double,
        waited: Double = 0, reason: String? = nil
    ) -> Job {
        let started = now.addingTimeInterval(-start * 60)
        return Job(
            id: id, repo: repo, platform: platform, labels: [], status: status, name: name,
            queuedAt: started.addingTimeInterval(-waited), startedAt: started,
            completedAt: status.isTerminal ? started.addingTimeInterval(minutes * 60) : nil,
            exitReason: reason)
    }

    func summarize(_ jobs: [Job], starts: [String: Date] = [:], hours: Double = 24) -> StatsResponse {
        StatsBuilder.summarize(
            jobs: jobs, runnerStarts: starts, since: now.addingTimeInterval(-hours * 3600), now: now)
    }

    func utc(_ zone: String = "UTC") throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: zone))
        return calendar
    }

    @Test("leaves cancelled jobs out of the success rate and run times")
    func cancelledJobs() {
        let stats = summarize([
            job("1", start: 60, minutes: 10),
            job("2", status: .failed, start: 50, minutes: 20),
            job("3", status: .cancelled, start: 25, minutes: 1),
        ])
        #expect(stats.overall.tally == JobTally(completed: 1, failed: 1, cancelled: 1))
        #expect(stats.overall.tally.successRate == 0.5)
        #expect(stats.overall.run?.median == 900.0)
        #expect(stats.overall.busySeconds == 1860.0)
    }

    @Test("has no rate or durations when nothing finished")
    func empty() {
        let stats = summarize([])
        #expect(stats.overall.tally.successRate == nil)
        #expect(stats.overall.run == nil)
        #expect(stats.peakConcurrent == 0)
        #expect(stats.hours.isEmpty)
    }

    @Test("counts only jobs that finished in the window")
    func window() {
        let stats = summarize([
            job("old", start: 26 * 60, minutes: 10),
            job("straddles", start: 24 * 60 + 5, minutes: 10),
            job("running", status: .running, start: 5, minutes: 0),
        ])
        #expect(stats.overall.tally.total == 1)
    }

    @Test("a refused job counts as failed without a run time")
    func refused() {
        var refused = job(
            "1", status: .failed, start: 5, minutes: 0,
            reason: "the job asks for 32GB, more than the 12GB this node has")
        refused.startedAt = nil
        let stats = summarize([refused])
        #expect(stats.overall.tally.failed == 1)
        #expect(stats.overall.run == nil)
        #expect(stats.failures == [FailureCount(cause: .refused, count: 1)])
    }

    @Test(
        "tells the workflow's failures from the node's",
        arguments: [
            ("GitHub reported conclusion: failure", FailureCause.workflow),
            ("GitHub finished this job on runner x (failure) — releasing the runner", .workflow),
            ("the guest kernel OOM-killed a process in this container", .memory),
            ("daemon restarted while job was running", .node),
            ("runner exited without the job completing", .node),
        ])
    func causes(reason: String, cause: FailureCause) {
        #expect(FailureCause.of(reason: reason) == cause)
    }

    @Test("back-to-back jobs don't count as running at once, and running jobs do")
    func peak() {
        let backToBack = [job("1", start: 60, minutes: 10), job("2", start: 50, minutes: 10)]
        #expect(summarize(backToBack).peakConcurrent == 1)
        let running = [
            job("3", status: .running, start: 45, minutes: 0),
            job("4", status: .running, start: 30, minutes: 0),
        ]
        #expect(summarize(running).peakConcurrent == 2)
    }

    @Test("ignores a runner start left over from an attempt that was requeued")
    func startup() {
        let jobs = [job("1", start: 60, minutes: 10), job("2", start: 60, minutes: 10)]
        let stats = summarize(
            jobs,
            starts: [
                "1": now.addingTimeInterval(-3600 + 30),
                "2": now.addingTimeInterval(-7200),
            ])
        #expect(stats.overall.startup?.median == 30)
    }

    @Test("p90 is a duration that nine in ten jobs met")
    func percentiles() {
        #expect(DurationSummary([7])?.p90 == 7)
        let ten = DurationSummary((1...10).map(Double.init))
        #expect(ten?.median == 5.5)
        #expect(ten?.p90 == 9)
    }

    @Test("groups runs of a job by repository and name, most time first")
    func groups() {
        let stats = summarize([
            job("1", name: "lint", start: 90, minutes: 1),
            job("2", start: 80, minutes: 10),
            job("3", start: 60, minutes: 10),
            job("4", platform: .linux, repo: "acme/gizmos", start: 40, minutes: 5),
        ])
        #expect(stats.jobs.map(\.name) == ["build", "build", "lint"])
        #expect(stats.jobs.map(\.repo) == ["acme/widgets", "acme/gizmos", "acme/widgets"])
        #expect(stats.jobs.first?.tally.completed == 2)
        #expect(stats.repos.map(\.repo) == ["acme/widgets", "acme/gizmos"])
        #expect(stats.platforms.map(\.platform) == [.macos, .linux])
    }

    /// A day in Auckland starts at 11:00 UTC in summer, so the same two jobs
    /// share a day in UTC and not there.
    @Test("folds hours into days in the reader's time zone, with empty days kept")
    func series() throws {
        let stats = summarize(
            [job("1", start: 150, minutes: 1), job("2", start: 30, minutes: 1)], hours: 72)
        #expect(stats.series(by: .day, calendar: try utc()).map(\.tally.total) == [0, 0, 0, 2])
        #expect(
            stats.series(by: .day, calendar: try utc("Pacific/Auckland")).map(\.tally.total)
                == [0, 0, 1, 1])
    }

    @Test(
        "each range covers a whole number of steps",
        arguments: [(StatsRange.day, 24), (.week, 7), (.month, 30)])
    func ranges(range: StatsRange, steps: Int) throws {
        let calendar = try utc("Pacific/Auckland")
        let stats = StatsBuilder.summarize(
            jobs: [], runnerStarts: [:], since: range.start(now: now, calendar: calendar), now: now)
        #expect(stats.series(by: range.unit, calendar: calendar).count == steps)
    }
}
