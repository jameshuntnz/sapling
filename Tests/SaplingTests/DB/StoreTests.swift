import Foundation
import Testing

@testable import SaplingCore
@testable import SaplingDB

@Suite("Store")
struct StoreTests {
    func makeStore() throws -> SaplingStore {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        return store
    }

    func makeJob(_ id: String, platform: JobPlatform = .macos, status: JobStatus = .queued) -> Job {
        Job(
            id: id,
            nodeID: "mini",
            repo: "acme/widgets",
            workflowRunID: "999",
            platform: platform,
            labels: ["self-hosted", platform.rawValue],
            status: status,
            name: "build",
            queuedAt: Date()
        )
    }

    @Test("saves and reads a job, labels included")
    func jobRoundTrip() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))
        try await store.saveJob(makeJob("1"))

        let loaded = try await store.job(id: "1")
        #expect(loaded?.repo == "acme/widgets")
        #expect(loaded?.labels == ["self-hosted", "macos"])
        #expect(loaded?.platform == .macos)
    }

    /// The poller re-sees the same queued job every cycle until it starts, so
    /// insert has to be a no-op the second time.
    @Test("insertIfNew reports whether the job was new")
    func insertIfNew() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))

        #expect(try await store.insertJobIfNew(makeJob("1")))
        #expect(try await store.insertJobIfNew(makeJob("1")) == false)
        #expect(try await store.jobs().count == 1)
    }

    @Test("counts slots only for in-flight jobs")
    func slotAccounting() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))

        try await store.saveJob(makeJob("1", platform: .macos, status: .running))
        try await store.saveJob(makeJob("2", platform: .macos, status: .provisioning))
        try await store.saveJob(makeJob("3", platform: .macos, status: .completed))
        try await store.saveJob(makeJob("4", platform: .linux, status: .cleanup))
        try await store.saveJob(makeJob("5", platform: .linux, status: .queued))

        let slots = try await store.slotsInUse()
        #expect(slots[.macos] == 2)
        #expect(slots[.linux] == 1)
    }

    /// A VM and a container cost the host very different amounts beyond their
    /// guests, so each running job is charged its own platform's overhead.
    @Test("charges each running job its own platform's overhead")
    func committedMemoryPerPlatform() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))

        var vm = makeJob("1", platform: .macos, status: .running)
        vm.memoryMB = 5 * 1024
        var container = makeJob("2", platform: .linux, status: .running)
        container.memoryMB = 512
        try await store.saveJob(vm)
        try await store.saveJob(container)
        try await store.saveJob(makeJob("3", platform: .linux, status: .queued))

        let overhead: [JobPlatform: Int] = [.macos: 2, .linux: 1]
        #expect(
            try await store.committedMemoryMB(fallbackMB: 8 * 1024, overheadGB: overhead) == 8 * 1024 + 512)
        // A platform the caller left out is charged the largest overhead given.
        #expect(
            try await store.committedMemoryMB(fallbackMB: 8 * 1024, overheadGB: [.macos: 2]) == 9 * 1024 + 512
        )
    }

    /// After an unclean shutdown the VMs are gone but the rows still say
    /// "running", and would hold slots forever.
    @Test("fails jobs stranded by a crash")
    func orphanReconciliation() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))
        try await store.saveJob(makeJob("1", status: .running))
        try await store.saveJob(makeJob("2", status: .completed))

        let stranded = try await store.reconcileOrphanedJobs(reason: "daemon restarted")
        #expect(stranded.count == 1)
        #expect(try await store.job(id: "1")?.status == .failed)
        #expect(try await store.job(id: "1")?.exitReason == "daemon restarted")
        #expect(try await store.job(id: "2")?.status == .completed)

        let slots = try await store.slotsInUse()
        #expect((slots[.macos] ?? 0) == 0)

        // The failure is recorded in the event log too, so the UI can explain
        // what happened rather than showing a job that silently changed.
        let events = try await store.events(jobID: "1")
        #expect(events.contains { $0.event == RunEventName.jobFailed })
    }

    @Test("returns events in order and supports tailing from an offset")
    func eventLog() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))
        try await store.saveJob(makeJob("1"))

        for index in 1...5 {
            try await store.appendEvent(jobID: "1", event: RunEventName.log, detail: "line \(index)")
        }

        let all = try await store.events(jobID: "1")
        #expect(all.count == 5)
        #expect(all.first?.detail == "line 1")

        let after = try await store.events(jobID: "1", afterID: all[1].id)
        #expect(after.count == 3)
        #expect(after.first?.detail == "line 3")
    }

    @Test("join tokens are single-use and expire")
    func joinTokens() async throws {
        let store = try makeStore()
        let token = try await store.createJoinToken(ttl: 60)
        #expect(try await store.consumeJoinToken(token.token))
        #expect(try await store.consumeJoinToken(token.token) == false)
        #expect(try await store.consumeJoinToken("nonsense") == false)

        let expired = try await store.createJoinToken(ttl: -1)
        #expect(try await store.consumeJoinToken(expired.token) == false)
    }

    /// Anyone on the tailnet can ask for one, so they must not pile up.
    @Test("only the newest join tokens stay outstanding")
    func joinTokenCap() async throws {
        let store = try makeStore()
        var tokens: [String] = []
        for _ in 0..<(SaplingStore.maxOutstandingJoinTokens + 5) {
            tokens.append(try await store.createJoinToken(ttl: 60).token)
        }
        #expect(try await store.consumeJoinToken(tokens[0]) == false)
        #expect(try await store.consumeJoinToken(tokens[tokens.count - 1]))
    }

    @Test("prunes only old terminal jobs")
    func pruning() async throws {
        let store = try makeStore()
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: Date(), status: .online))
        try await store.saveJob(makeJob("old", status: .completed))
        try await store.saveJob(makeJob("running", status: .running))

        // updated_at is set on write, so age it directly.
        try await store.writer.write { db in
            try db.execute(
                sql: "UPDATE jobs SET updated_at = ? WHERE id = 'old'",
                arguments: [Date().addingTimeInterval(-40 * 86400)])
        }

        let pruned = try await store.pruneJobs(olderThan: Date().addingTimeInterval(-30 * 86400))
        #expect(pruned == 1)
        #expect(try await store.job(id: "old") == nil)
        #expect(try await store.job(id: "running") != nil)
    }

    @Test("keeps daemon state across reads")
    func daemonState() async throws {
        let store = try makeStore()
        try await store.setState(SaplingStore.StateKey.lastPollError, "boom")
        #expect(try await store.state(SaplingStore.StateKey.lastPollError) == "boom")
        try await store.setState(SaplingStore.StateKey.lastPollError, nil)
        #expect(try await store.state(SaplingStore.StateKey.lastPollError) == nil)
    }
}

/// A job that failed on this node but is still queued on GitHub must be offered again.
///
/// Discovery skips ids it has already seen, so without this a transient VM failure strands the job until
/// GitHub's own timeout.
@Suite("Requeueing after local failure")
struct RequeueTests {
    func makeStore() async throws -> SaplingStore {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        try await store.upsertNode(
            Node(id: "mini", name: "mini", platform: "darwin/arm64", lastSeenAt: nil, status: .online))
        return store
    }

    func failedJob(_ id: String, completedAt: Date) -> Job {
        Job(
            id: id, nodeID: "mini", repo: "acme/widgets", platform: .macos,
            labels: ["self-hosted", "macos"], status: .failed, name: "build",
            queuedAt: completedAt.addingTimeInterval(-300),
            startedAt: completedAt.addingTimeInterval(-290),
            completedAt: completedAt, exitReason: "VM never booted")
    }

    @Test("requeues a failed job and clears its failure state")
    func requeuesFailedJob() async throws {
        let store = try await makeStore()
        try await store.saveJob(failedJob("1", completedAt: Date().addingTimeInterval(-600)))

        let requeued = try await store.requeueJob(id: "1", failedBefore: Date(), maxAttempts: 3)
        #expect(requeued == .requeued(attempt: 1))

        let job = try #require(try await store.job(id: "1"))
        #expect(job.status == .queued)
        // Stale timing and a stale reason would misreport the retry.
        #expect(job.startedAt == nil)
        #expect(job.completedAt == nil)
        #expect(job.exitReason == nil)
    }

    /// Without a cooldown, a job that fails instantly respins every cycle.
    @Test("leaves a just-failed job alone until the cooldown passes")
    func respectsCooldown() async throws {
        let store = try await makeStore()
        try await store.saveJob(failedJob("1", completedAt: Date()))

        let tooSoon = try await store.requeueJob(
            id: "1", failedBefore: Date().addingTimeInterval(-120), maxAttempts: 3)
        #expect(tooSoon == .notEligible)
        #expect(try await store.job(id: "1")?.status == .failed)
    }

    /// Requeueing a job that's mid-flight would double-run it.
    @Test("never disturbs a job that is still running")
    func ignoresActiveJobs() async throws {
        let store = try await makeStore()
        for status in JobStatus.allCases where status.occupiesSlot {
            let id = status.rawValue
            try await store.saveJob(
                Job(
                    id: id, nodeID: "mini", repo: "acme/widgets", platform: .linux,
                    labels: [], status: status))
            #expect(try await store.requeueJob(id: id, failedBefore: Date(), maxAttempts: 3) == .notEligible)
            #expect(try await store.job(id: id)?.status == status)
        }
    }

    @Test("ignores a job it has never seen")
    func ignoresUnknownJob() async throws {
        let store = try await makeStore()
        #expect(try await store.requeueJob(id: "nope", failedBefore: Date(), maxAttempts: 3) == .notEligible)
    }

    /// A completed job is terminal too, but GitHub would not still be
    /// reporting it queued — and if it did, rerunning is the right answer.
    @Test("requeues a completed job as readily as a failed one")
    func requeuesCompleted() async throws {
        let store = try await makeStore()
        var job = failedJob("1", completedAt: Date().addingTimeInterval(-600))
        job.status = .completed
        job.exitReason = nil
        try await store.saveJob(job)
        #expect(
            try await store.requeueJob(id: "1", failedBefore: Date(), maxAttempts: 3) == .requeued(attempt: 1)
        )
    }
}
