import Foundation
import SaplingCore
import SaplingDB

/// Discovering work on GitHub, and deciding what this node may run.
///
/// Discovery and dispatch are deliberately separate: a cordoned node still
/// records what's queued so the UI stays useful while work is held back.
extension NodeAgent {
    func pollLoop() async {
        while !Task.isCancelled {
            // Read per cycle, not once: `sapling config reload` can change the
            // interval under a running loop, and a value captured before the
            // loop would hold the old one until the daemon restarted.
            let interval = Duration.seconds(max(5, config.github.pollIntervalSeconds))
            do {
                try await pollOnce()
                try await store.setState(
                    SaplingStore.StateKey.lastPollAt, ISO8601DateFormatter().string(from: Date()))
                try await store.setState(SaplingStore.StateKey.lastPollError, nil)
            } catch {
                Log.error("poll failed: \(error.localizedDescription)")
                try? await store.setState(SaplingStore.StateKey.lastPollError, error.localizedDescription)
            }
            try? await store.touchNode(id: nodeID)
            try? await Task.sleep(for: interval)
        }
    }

    func pollOnce() async throws {
        let status = await currentStatus()

        // Discover work even while cordoned, so the UI still shows what is
        // waiting — just don't dispatch any of it.
        var stillQueued: [String: Set<String>] = [:]
        var refusedRuns: [String: String] = [:]
        var assigned: [String: WorkflowJob] = [:]
        var discoveryError: (any Error)?
        for repo in await watchedRepos() {
            do {
                let found = try await discoverQueuedJobs(in: repo)
                stillQueued[repo] = found.queued
                refusedRuns.merge(found.refusedRuns) { existing, _ in existing }
                assigned.merge(found.assigned) { existing, _ in existing }
            } catch {
                // One unreachable repo shouldn't stop us polling the others,
                // and a repo that didn't answer is simply left out of
                // `stillQueued` so nothing judges its jobs abandoned.
                discoveryError = error
            }
        }
        await noteRefusedRuns(refusedRuns)
        await recordAssignments(assigned)

        // Runs even when discovery partly failed: a job GitHub cancelled is
        // holding a VM right now, and a flaky poll is no reason to leave it
        // holding one for another two hours.
        await reconcileAbandonedJobs(stillQueued: stillQueued)

        if let discoveryError { throw discoveryError }
        guard status.acceptsNewJobs else { return }
        try await dispatchQueuedJobs()
        try await releaseIdleRunners()
    }

    /// What one repository's poll turned up.
    struct RepoPoll {
        /// Job ids GitHub reported as queued in runs this node may run.
        let queued: Set<String>
        /// Runs refused on provenance, keyed `repo#runID` so a run is only
        /// ever spoken about once, with the sentence to log for it.
        let refusedRuns: [String: String]
        /// In-progress jobs, keyed by runner name.
        let assigned: [String: WorkflowJob]
    }

    /// Record everything GitHub reports queued for one repo.
    ///
    /// - Parameter repo: The repository to poll.
    /// - Returns: The ids GitHub reported as queued — which is also the
    ///   evidence that anything *not* in it has stopped waiting — and the runs
    ///   skipped because their code did not come from `repo`.
    /// - Throws: If GitHub cannot be reached, or the store cannot be written.
    private func discoverQueuedJobs(in repo: String) async throws -> RepoPoll {
        var seen: Set<String> = []
        let work = try await github.queuedWork(repo: repo)
        let refused = Dictionary(
            uniqueKeysWithValues: work.refusedRuns.map {
                ("\(repo)#\($0.id)", "not running \(repo) run \($0.id): \($0.reason)")
            })

        for job in work.jobs {
            seen.insert(String(job.id))
            guard let platform = platform(matching: job.labels) else { continue }

            // Refused here rather than queued. A request this node can never
            // satisfy is not a job waiting for capacity, it is a job waiting
            // forever, and a queue that silently holds one is worse than a
            // workflow that fails saying why.
            let sized = JobSizing.memoryMB(
                labels: job.labels, platform: platform, config: config)
            if let reason = JobSizing.unschedulableReason(
                memoryMB: sized,
                platform: platform,
                budgetGB: memoryBudgetGB,
                overheadGB: config.node.overheadGB(for: platform),
                ceilingGB: platform == .macos ? config.macos.maxMemoryGB : config.linux.maxMemoryGB)
            {
                await refuse(job: job, repo: repo, platform: platform, reason: reason)
                continue
            }

            let record = Job(
                id: String(job.id),
                nodeID: nodeID,
                repo: repo,
                workflowRunID: String(job.runId),
                platform: platform,
                labels: job.labels,
                status: .queued,
                name: job.name,
                queuedAt: Date(),
                memoryMB: sized
            )
            if try await store.insertJobIfNew(record) {
                Log.info("queued \(repo) #\(job.id) \"\(job.name)\" (\(platform.rawValue))")
                await noteUnreadableSize(of: record)
                continue
            }
            // GitHub still wants it run, so a local failure shouldn't strand it
            // until GitHub's own timeout hours from now — but only so often.
            switch try await store.requeueJob(
                id: record.id,
                failedBefore: Date().addingTimeInterval(-Self.requeueCooldown),
                maxAttempts: Self.maxJobAttempts
            ) {
            case .requeued(let attempt):
                Log.info("re-queued \(repo) #\(job.id) after a local failure (attempt \(attempt))")
            case .exhausted(let attempts):
                Log.error(
                    "giving up on \(repo) #\(job.id) after \(attempts) failed attempts on this node")
                await handleExhaustedJob(record)
            case .notEligible:
                break
            }
        }
        return RepoPoll(queued: seen, refusedRuns: refused, assigned: work.assigned)
    }

    /// Says once, per run, that a run was refused on where its code came from.
    ///
    /// Nothing is recorded against the job table and nothing is sent to GitHub.
    /// A refused run is not this node's work — filing thousands of a public
    /// repository's fork pull requests as failed jobs would bury the real ones
    /// — and cancelling is a whole-run operation, so declining a fork's job
    /// would also kill the GitHub-hosted jobs beside it in a contributor's
    /// pull request. The consequence, stated because it is invisible
    /// otherwise: a fork's job that asked for this node's labels sits queued on
    /// GitHub until GitHub's own timeout. `ForkPolicy` explains the GitHub-side
    /// setting that stops it being queued at all.
    ///
    /// - Parameter refused: Every run refused this cycle, keyed `repo#runID`.
    func noteRefusedRuns(_ refused: [String: String]) async {
        var newlyRefused = 0
        for (key, message) in refused.sorted(by: { $0.key < $1.key })
        where !refusedForkRuns.contains(key) {
            Log.warn(message)
            newlyRefused += 1
        }
        // Replaced rather than accumulated, so the set stays bounded by what
        // GitHub currently has queued instead of growing for the life of the
        // daemon. A run that leaves the queue and comes back is worth a second
        // line anyway.
        refusedForkRuns = Set(refused.keys)

        guard newlyRefused > 0 else { return }
        forkRunsRefused += newlyRefused
        try? await store.setState(
            SaplingStore.StateKey.forkRunsRefused, String(forkRunsRefused))
    }

    /// Records a job this node can never run, and tells GitHub if it safely can.
    ///
    /// Written to the store as failed rather than only logged: a refusal a
    /// person has to find in the daemon log is a job that, from every angle
    /// they actually look at, simply never ran.
    ///
    /// GitHub cannot be told directly. Every workflow-job endpoint in its REST
    /// API is a read, so the only lever is cancelling the whole run — which
    /// `handleExhaustedJob` already does, and only when no sibling is working
    /// in that run. Reused rather than reinvented, because the sibling check is
    /// the part that makes it safe.
    ///
    /// Acted on once, on first sighting. GitHub keeps reporting the job queued
    /// until its own timeout, and re-cancelling a run every poll would be noise
    /// at best.
    func refuse(job: WorkflowJob, repo: String, platform: JobPlatform, reason: String) async {
        Log.error("refusing \(repo) #\(job.id): \(reason)")
        let record = Job(
            id: String(job.id),
            nodeID: nodeID,
            repo: repo,
            workflowRunID: String(job.runId),
            platform: platform,
            labels: job.labels,
            status: .failed,
            name: job.name,
            queuedAt: Date(),
            completedAt: Date(),
            exitReason: reason
        )
        guard (try? await store.insertJobIfNew(record)) == true else { return }
        await recordEvent(record.id, RunEventName.jobFailed, reason)
        await handleExhaustedJob(record)
    }

    /// Which platform, if any, can run a job with these labels.
    ///
    /// Matches GitHub's own rule: a runner is eligible when its label set is
    /// a superset of the job's — with `image:` and `mem:` selectors removed
    /// first, since they name what the job wants rather than a capability the
    /// node has to advertise. Leaving either in would make every job that asks
    /// for an image or a memory size ineligible everywhere.
    func platform(matching labels: [String]) -> JobPlatform? {
        let requested = Set(RunnerImageSelector.parse(labels).capabilities)
        if config.macos.enabled, requested.isSubset(of: Set(config.macos.labels)) {
            return .macos
        }
        if config.linux.enabled, requested.isSubset(of: Set(config.linux.labels)) {
            return .linux
        }
        return nil
    }

    func dispatch(_ job: Job, memoryMB: Int) async {
        // Checked before the first await, and counted until the job is in
        // `runningJobs`, so a restart can never land between claim and track.
        guard !dispatchHeld, !(linuxDispatchHeld && job.platform == .linux) else { return }
        // A job requeued from its own task is queued a moment before that task ends.
        guard runningJobs[job.id] == nil else { return }
        dispatchesInFlight += 1
        defer { dispatchesInFlight -= 1 }

        // Claim the slot in the database before anything can await, so the
        // next poll cycle can't see this job as still queued.
        do {
            let attempt = try await store.claimJob(id: job.id)
            // Recorded with the claim, so the reservation and the slot are
            // taken in the same breath — a restart between the two would leave
            // a running job the budget cannot see.
            try await store.setJobMemoryMB(id: job.id, memoryMB: memoryMB)
            try await store.appendEvent(
                jobID: job.id,
                event: RunEventName.jobClaimed,
                detail: attempt > 1 ? "\(config.node.name) (attempt \(attempt))" : config.node.name
            )
        } catch {
            Log.error("could not claim job \(job.id): \(error.localizedDescription)")
            return
        }

        var sized = job
        sized.memoryMB = memoryMB
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(sized)
            await self.recordPeakMemory(jobID: job.id, platform: job.platform)
            await self.finishTracking(jobID: job.id)
        }
        runningJobs[job.id] = task
    }

    func finishTracking(jobID: String) {
        runningJobs[jobID] = nil
    }

    /// Saves the high-water mark of a finished job's environment.
    ///
    /// Written at the end rather than sampled into the database throughout:
    /// the samples are a window worth ten minutes and the peak is the only part
    /// anyone asks about afterwards, when the question is whether the job's
    /// `mem:` label is the right size.
    func recordPeakMemory(jobID: String, platform: JobPlatform) async {
        let resources = await jobStats.resources(jobID: jobID, platform: platform)
        guard let peak = resources.peak, peak.memoryFootprint > 0 else { return }
        try? await store.setJobPeakMemory(id: jobID, bytes: peak.memoryFootprint)
    }
}
