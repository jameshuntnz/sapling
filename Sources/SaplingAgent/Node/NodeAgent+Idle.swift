import Foundation
import SaplingCore
import SaplingDB

/// Runners that are connected but that GitHub has given no job.
///
/// Usually GitHub's delay rather than this node's fault, so waiting never
/// counts as a failed attempt.
extension NodeAgent {
    /// How long a runner may sit idle before a waiting job can have its place.
    ///
    /// Well past a normal assignment, which takes seconds. Any shorter and a
    /// GitHub backlog would see runners replaced before their turn came.
    static let idleRunnerLimit: TimeInterval = 30 * 60

    /// Stops the longest-idle runners if that lets a different job start.
    ///
    /// - Parameter now: The time to measure waits against.
    /// - Throws: If the store cannot be read.
    func releaseIdleRunners(now: Date = Date()) async throws {
        for job in try await idleJobsToRelease(now: now) {
            // Last, because GitHub may assign a job right up to this answer.
            guard await retireIdleRunner(of: job) else { continue }
            await stopIdleRunner(of: job)
        }
    }

    /// The fewest idle jobs whose release would let a queued job start.
    func idleJobsToRelease(now: Date) async throws -> [Job] {
        guard !dispatchHeld, !heldForDisk else { return [] }
        let active = try await store.activeJobs()
        // Room is already on its way; judge again once it is free.
        guard !active.contains(where: { $0.status == .cleanup }) else { return [] }

        let waits = await awaitingAssignment()
        let idle =
            active
            .filter { job in
                guard job.assignedJobID == nil, let since = waits[job.id] else { return false }
                return now.timeIntervalSince(since) >= Self.idleRunnerLimit
            }
            .sorted { (waits[$0.id] ?? now) < (waits[$1.id] ?? now) }
        guard !idle.isEmpty else { return [] }

        let watched = Set(await watchedRepos().map { $0.lowercased() })
        let queued = QueueExplainer.schedulingOrder(try await store.jobs(status: .queued, limit: 50))
            .filter { watched.contains($0.repo.lowercased()) }
        // An idle runner can already take a queued job like its own.
        guard queued.contains(where: { job in !idle.contains { Self.interchangeable($0, job) } })
        else { return [] }

        for count in 0...idle.count {
            let released = Set(idle.prefix(count).map(\.id))
            if canStartAny(of: queued, alongside: active.filter { !released.contains($0.id) }) {
                return Array(idle.prefix(count))
            }
        }
        return []
    }

    /// Whether a runner started for one job could be given the other.
    private static func interchangeable(_ lhs: Job, _ rhs: Job) -> Bool {
        lhs.repo == rhs.repo && Set(lhs.labels) == Set(rhs.labels)
    }

    /// Whether the scheduler would start any of these, by the same rules as
    /// `dispatchQueuedJobs`.
    private func canStartAny(of queued: [Job], alongside active: [Job]) -> Bool {
        let inUse = Dictionary(grouping: active, by: \.platform).mapValues(\.count)
        let budgetMB = memoryBudgetGB * MemorySize.mbPerGB
        let candidates = queued.filter {
            !blockedByOtherPlatform($0.platform, inUse: inUse) && chargeMB(for: $0) <= budgetMB
        }
        let blocked = QueueExplainer.explain(
            queued: candidates,
            inUse: inUse,
            capacity: [.macos: capacity(for: .macos), .linux: capacity(for: .linux)],
            nodeCapacity: nodeCapacity,
            committedMB: active.reduce(0) { $0 + chargeMB(for: $1) },
            budgetMB: budgetMB,
            sizeOf: chargeMB(for:))
        return candidates.contains { blocked[$0.id] == nil }
    }

    private func chargeMB(for job: Job) -> Int {
        config.node.chargeMB(
            memoryMB: memoryMB(for: job) ?? defaultMemoryMB(for: job.platform), platform: job.platform)
    }

    /// Tears down a deregistered runner and requeues the job it was for.
    private func stopIdleRunner(of job: Job) async {
        guard let task = runningJobs[job.id] else { return }
        // Holds its slot until teardown finishes, as in `abandon`.
        try? await store.updateJobStatus(id: job.id, status: .cleanup)
        task.cancel()
        Task.detached { [weak self, store] in
            await task.value
            guard (try? await store.job(id: job.id))?.status == .cleanup else { return }
            await self?.requeueUnassigned(
                jobID: job.id, detail: "GitHub gave this runner no job; making room for another job")
        }
    }

    /// Sends a job whose runner was never given work to the back of the queue.
    func requeueUnassigned(jobID: String, detail: String) async {
        do {
            guard try await store.returnUnassignedJob(id: jobID) else { return }
            await recordEvent(jobID, RunEventName.jobRequeued, detail)
            Log.info("job \(jobID) returned to the queue: \(detail)")
        } catch {
            Log.error("could not requeue job \(jobID): \(error.localizedDescription)")
        }
    }
}
