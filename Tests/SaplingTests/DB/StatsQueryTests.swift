import Foundation
import GRDB
import Testing

@testable import SaplingCore
@testable import SaplingDB

@Suite("Stats queries")
struct StatsQueryTests {
    func save(_ id: String, _ status: JobStatus, finishedHoursAgo hours: Double?, in store: SaplingStore)
        async throws
    {
        try await store.saveJob(
            Job(
                id: id, repo: "acme/widgets", platform: .macos, labels: [], status: status,
                completedAt: hours.map { Date().addingTimeInterval(-$0 * 3600) }))
    }

    @Test("reads jobs finished since a time, and those holding a slot")
    func jobs() async throws {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        try await save("recent", .completed, finishedHoursAgo: 1, in: store)
        try await save("old", .completed, finishedHoursAgo: 48, in: store)
        try await save("running", .running, finishedHoursAgo: nil, in: store)
        try await save("queued", .queued, finishedHoursAgo: nil, in: store)

        let jobs = try await store.jobsForStats(since: Date().addingTimeInterval(-86400))
        #expect(Set(jobs.map(\.id)) == ["recent", "running"])
    }

    @Test("lists only jobs started more than once")
    func jobStarts() async throws {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        for (id, claims) in [("once", 1), ("twice", 2)] {
            try await save(id, .queued, finishedHoursAgo: nil, in: store)
            for _ in 0..<claims { try await store.claimJob(id: id) }
            try await store.updateJobStatus(id: id, status: .completed, completedAt: Date())
        }
        let starts = try await store.jobStarts(since: Date().addingTimeInterval(-60))
        #expect(starts == ["twice": 2])
    }

    @Test("reads the last runner start of each job, on either platform")
    func runnerStarts() async throws {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        let first = Date(timeIntervalSince1970: 1_798_000_000)
        for id in ["mac", "linux"] { try await save(id, .completed, finishedHoursAgo: 0, in: store) }
        for (job, offset, event) in [
            ("mac", 0.0, RunEventName.runnerStarted), ("mac", 60, RunEventName.runnerStarted),
            ("mac", 90, RunEventName.log), ("linux", 5, RunEventName.containerStarted),
        ] {
            try await store.appendEvent(
                RunEvent(jobID: job, ts: first.addingTimeInterval(offset), event: event))
        }
        let starts = try await store.runnerStarts(since: first)
        #expect(starts == ["mac": first.addingTimeInterval(60), "linux": first.addingTimeInterval(5)])
    }

    /// Without it the query reads every log line the node has kept.
    @Test("finds runner starts through their own index")
    func usesIndex() async throws {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        let plan = try await store.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN SELECT job_id, MAX(ts) AS started FROM runs
                    WHERE event IN \(SaplingMigrations.runnerStartEvents) AND ts >= ?
                    GROUP BY job_id
                    """,
                arguments: [Date()]
            ).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("idx_runs_runner_started") }, "\(plan)")
    }
}
