import Foundation
import GRDB
import SaplingCore

/// Reads behind `GET /api/v1/stats`.
extension SaplingStore {
    /// Jobs that finished since a time, plus those holding a slot now.
    ///
    /// - Parameter since: Leave out jobs that finished before this.
    /// - Returns: The jobs, in no particular order.
    /// - Throws: If the database cannot be read.
    public func jobsForStats(since: Date) async throws -> [Job] {
        let active = JobStatus.allCases.filter(\.occupiesSlot).map(\.rawValue)
        return try await writer.read { db in
            // `updated_at` never precedes `completed_at`, and it has the index.
            let finished =
                try JobRecord
                .filter(Column("updated_at") >= since && Column("completed_at") >= since)
                .filter(!active.contains(Column("status")))
                .fetchAll(db)
            let running = try JobRecord.filter(active.contains(Column("status"))).fetchAll(db)
            return (finished + running).map(\.model)
        }
    }

    /// How many times this node started each job that finished since a time.
    ///
    /// Only jobs started more than once are listed. The count is one too high
    /// for a job the node gave up on, so it says whether, not how often.
    ///
    /// - Parameter since: Leave out jobs that finished before this.
    /// - Returns: Starts keyed by job id.
    /// - Throws: If the database cannot be read.
    public func jobStarts(since: Date) async throws -> [String: Int] {
        try await writer.read { db in
            let records =
                try JobRecord
                .filter(Column("updated_at") >= since && Column("completed_at") >= since)
                .filter(Column("attempts") > 1)
                .fetchAll(db)
            return Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.attempts) })
        }
    }

    /// When each job's runner or container last started, by job id.
    ///
    /// - Parameter since: Leave out starts before this.
    /// - Returns: Start times keyed by job id.
    /// - Throws: If the database cannot be read.
    public func runnerStarts(since: Date) async throws -> [String: Date] {
        try await writer.read { db in
            // The event names have to be literals for the partial index to apply.
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT job_id, MAX(ts) AS started FROM runs
                    WHERE event IN \(SaplingMigrations.runnerStartEvents) AND ts >= ?
                    GROUP BY job_id
                    """,
                arguments: [since])
            var starts: [String: Date] = [:]
            for row in rows { starts[row["job_id"]] = row["started"] }
            return starts
        }
    }
}
