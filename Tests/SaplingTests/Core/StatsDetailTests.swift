import Foundation
import Testing

@testable import SaplingCore

/// The comparisons, streaks and load figures; the basics are in `StatsTests`.
@Suite("Stats detail")
struct StatsDetailTests {
    /// Midday UTC on 27 December 2026, a Sunday.
    let now = Date(timeIntervalSince1970: 1_798_372_800)

    func job(
        _ id: String, _ status: JobStatus = .completed, platform: JobPlatform = .macos,
        name: String = "build", start: Double, minutes: Double
    ) -> Job {
        let started = now.addingTimeInterval(-start * 60)
        return Job(
            id: id, repo: "acme/widgets", platform: platform, labels: [], status: status, name: name,
            queuedAt: started, startedAt: started,
            completedAt: status.isTerminal ? started.addingTimeInterval(minutes * 60) : nil)
    }

    func summarize(_ jobs: [Job], hours: Double = 4, comparing: Bool = false) -> StatsResponse {
        StatsBuilder.summarize(
            jobs: jobs,
            previousSince: comparing ? now.addingTimeInterval(-hours * 7200) : nil,
            since: now.addingTimeInterval(-hours * 3600), now: now)
    }

    @Test("splits the window by how many jobs were running")
    func secondsAtOnce() {
        let stats = summarize([
            job("1", start: 120, minutes: 60),
            job("2", start: 90, minutes: 60),
            job("3", .running, start: 10, minutes: 0),
        ])
        let expected: [TimeInterval] = [8400, 4200, 1800]
        #expect(stats.secondsAtOnce == expected)
        #expect(stats.peakConcurrent == 2)
    }

    @Test("charges slot time to the hours it was used in, not where the job ended")
    func slotTime() {
        let stats = summarize([
            job("1", start: 150, minutes: 60),
            job("2", .running, platform: .linux, start: 15, minutes: 0),
        ])
        let macOS: [TimeInterval] = [1800, 1800, 0]
        let linux: [TimeInterval] = [0, 0, 900]
        #expect(stats.hours.map(\.macOSSeconds) == macOS)
        #expect(stats.hours.map(\.linuxSeconds) == linux)
        #expect(stats.hours.map(\.tally.total) == [0, 1, 0])
    }

    @Test("counts only the part of a job inside the window")
    func clipped() {
        let stats = summarize([job("1", start: 250, minutes: 20)])
        let used = stats.hours.reduce(0) { $0 + $1.macOSSeconds }
        #expect(used == 600)
        let expected: [TimeInterval] = [13800, 600]
        #expect(stats.secondsAtOnce == expected)
    }

    @Test("a streak ends at the last different result, and cancelled jobs don't end it")
    func streaks() {
        let stats = summarize([
            job("1", start: 100, minutes: 1),
            job("2", .failed, start: 90, minutes: 1),
            job("3", .cancelled, start: 80, minutes: 1),
            job("4", .failed, start: 70, minutes: 1),
            job("5", name: "lint", start: 60, minutes: 1),
        ])
        #expect(stats.passingStreak == 1)
        #expect(stats.failingNow.map(\.name) == ["build"])
        #expect(stats.failingNow.first?.failingStreak == 2)
    }

    @Test("compares a job's speed only with enough runs on both sides")
    func speedChanges() throws {
        var jobs: [Job] = []
        for index in 0..<3 {
            let gap = Double(index) * 10
            jobs.append(job("old\(index)", start: 300 + gap, minutes: 4))
            jobs.append(job("new\(index)", start: 60 + gap, minutes: 6))
        }
        jobs.append(job("lint-old", name: "lint", start: 300, minutes: 1))
        jobs.append(job("lint-new", name: "lint", start: 60, minutes: 5))

        let stats = summarize(jobs, comparing: true)
        #expect(stats.previous?.tally.total == 4)
        let change = try #require(stats.speedChanges.first)
        #expect(stats.speedChanges.count == 1)
        #expect(change.group.name == "build")
        #expect(change.change == 0.5)
    }

    @Test("puts a run on a limit in the group above it")
    func runLengths() {
        let stats = summarize([job("1", start: 100, minutes: 1), job("2", start: 90, minutes: 0.5)])
        #expect(stats.runLengths.map(\.count) == [1, 1, 0, 0, 0, 0, 0, 0])
    }

    @Test("names the longest run, leaving out cancelled jobs")
    func records() {
        let stats = summarize([
            job("1", start: 100, minutes: 5), job("2", .cancelled, start: 90, minutes: 50),
        ])
        #expect(stats.longestRun == StatsRecord(jobID: "1", name: "build", seconds: 300))
    }

    @Test("places finished jobs by local weekday and hour")
    func weekdayHours() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        calendar.firstWeekday = 2
        let grid = summarize([job("1", start: 30, minutes: 1)]).weekdayHours(calendar: calendar)
        #expect(grid[6][11] == 1)
        let total = grid.joined().reduce(0, +)
        #expect(total == 1)
    }

    @Test("averages survive being added together")
    func means() {
        var first = RunningMean()
        first.add(10)
        var second = RunningMean()
        second.add(20)
        second.add(30)
        first.add(second)
        #expect(first.mean == 20)
        #expect(RunningMean().mean == nil)
    }
}
