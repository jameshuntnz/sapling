import Foundation
import SaplingCore
import SaplingDB

/// Letting go of work GitHub has withdrawn.
///
/// A cancelled job is not a job that fails — it is a job that never arrives.
/// The JIT runner boots, registers, prints "Listening for Jobs", and then waits
/// for an assignment GitHub will never send, holding one of two macOS slots
/// until the job timeout expires two hours later. Nothing in the runner's own
/// output suggests anything is wrong, and its exit code never comes, so asking
/// GitHub is the only way to find out.
extension NodeAgent {
    /// Conclusions that mean no runner assignment is ever coming.
    ///
    /// Deliberately narrow. A job GitHub has concluded as `success` or
    /// `failure` is one whose runner is already exiting under its own power,
    /// and killing that VM mid-exit would truncate the log upload — `finalize`
    /// handles those. These two produce no assignment at all.
    static let abandonedConclusions: Set<String> = ["cancelled", "skipped"]

    /// Ask GitHub about everything this node is holding, and release whatever
    /// GitHub has taken back.
    ///
    /// - Parameter stillQueued: The job ids GitHub reported queued this cycle,
    ///   per repo. Only repos that actually answered appear, so a failed poll
    ///   can never make a live job look abandoned.
    func reconcileAbandonedJobs(stillQueued: [String: Set<String>]) async {
        await releaseAbandonedRunningJobs()
        await retireAbandonedQueuedJobs(stillQueued: stillQueued)
    }

    /// Jobs this node is actively running that GitHub has cancelled.
    private func releaseAbandonedRunningJobs() async {
        let active = (try? await store.activeJobs()) ?? []
        for job in active {
            // `.cleanup` means teardown is already under way — including from
            // an earlier pass through here, which is what stops this asking
            // GitHub about the same job on every cycle.
            guard job.status != .cleanup, runningJobs[job.id] != nil else { continue }
            guard !(await hasTakenAnotherJob(job)) else { continue }
            guard let release = await abandonment(of: job) else { continue }
            // A runner that took this very job can't be given another.
            if !release.ranHere, !(await retireIdleRunner(of: job)) { continue }
            await abandon(job, reason: release.reason, as: release.status)
        }
    }

    /// Why GitHub will never assign this job, how to record it, and whether
    /// our runner is the one that took it, or `nil` if it still might.
    ///
    /// Says nothing about whether the runner is idle: GitHub may have given it
    /// a different job.
    private func abandonment(
        of job: Job
    ) async -> (reason: String, status: JobStatus, ranHere: Bool)? {
        guard let jobID = Int64(job.id) else { return nil }
        let assignedHere = job.assignedJobID == job.id
        do {
            let remote = try await github.job(repo: job.repo, jobID: jobID)
            guard remote.isCompleted, let conclusion = remote.conclusion else { return nil }
            if Self.abandonedConclusions.contains(conclusion) {
                let ranHere =
                    assignedHere
                    || (remote.runnerName != nil && remote.runnerName == runnerNames[job.id])
                return ("GitHub \(conclusion) this job — releasing the runner", .cancelled, ranHere)
            }
            // Finished, and by a runner that isn't ours: the job was handed back
            // here after it had in fact run, or GitHub gave it to a sibling
            // with the same labels. GitHub names the runner, so this never
            // mistakes that for our own runner finishing.
            guard let ranOn = remote.runnerName, ranOn != runnerNames[job.id] else { return nil }
            return (
                "GitHub finished this job on runner \(ranOn) (\(conclusion)) — releasing the runner",
                conclusion == "success" ? .completed : .failed,
                false
            )
        } catch let error as GitHubError where error.statusCode == 404 {
            return (
                "this job no longer exists on GitHub — releasing the runner", .cancelled, assignedHere
            )
        } catch {
            // A poll that couldn't reach GitHub tells us nothing about the job.
            return nil
        }
    }

    /// Stop a running job, and account for it from outside its own task.
    ///
    /// The bookkeeping deliberately does not live in `execute`'s catch block.
    /// GRDB honours task cancellation, so a cancelled job task cannot write to
    /// the store at all — every `try?` around `updateJobStatus` would swallow a
    /// `CancellationError` and leave the job `running` with its slot held
    /// forever, which is a slower version of the bug this path exists to fix.
    /// The poll task is not cancelled, so the recording happens here.
    ///
    /// - Parameters:
    ///   - job: The job to stop.
    ///   - reason: Why, recorded in the event log and on the job itself.
    ///   - status: How the job is recorded once torn down — `cancelled`
    ///     unless GitHub has already said how it really ended.
    private func abandon(_ job: Job, reason: String, as status: JobStatus = .cancelled) async {
        guard let task = runningJobs[job.id] else { return }
        Log.warn("job \(job.id): \(reason)")
        let event: String =
            switch status {
            case .completed: RunEventName.jobCompleted
            case .failed: RunEventName.jobFailed
            default: RunEventName.jobCancelled
            }
        await recordEvent(job.id, event, reason)

        // Still holds its slot: the VM is not gone until teardown says so, and
        // handing the slot over early is how a third VM gets cloned.
        try? await store.updateJobStatus(id: job.id, status: .cleanup)
        task.cancel()

        // Detached so the poll loop isn't blocked behind a VM shutdown, and so
        // this survives whatever happens to the cycle that started it.
        Task.detached { [store] in
            await task.value
            // Only if it is still the job we cancelled. A runner that happened
            // to finish in the same instant has already recorded its own real
            // outcome through `finalize`, and that one is the truthful answer.
            guard (try? await store.job(id: job.id))?.status == .cleanup else { return }
            try? await store.updateJobStatus(
                id: job.id, status: status, exitReason: reason, completedAt: Date())
            Log.info("job \(job.id) released (\(status.rawValue))")
        }
    }

    /// This node has stopped trying, so tell GitHub if we're allowed to.
    ///
    /// GitHub has no per-job cancel — confirmed against its REST API, where
    /// every workflow-job endpoint is a read. The only lever is "cancel this
    /// run", which takes the job's siblings with it, so it still happens only
    /// when the config asks for it.
    ///
    /// What it no longer does is act blind. The run is cancelled only when
    /// nothing else in it is working, and left alone when GitHub cannot be
    /// asked — not knowing is not permission to kill someone's build. Left
    /// off entirely, the job waits out GitHub's own timeout, measured at nine
    /// hours, which is why giving up is now said plainly rather than logged
    /// in passing.
    func handleExhaustedJob(_ job: Job) async {
        // Said plainly, because the consequence is invisible otherwise: this
        // node is done with the job and GitHub has no idea. It will keep the
        // job queued, waiting for a runner that is never coming, until its own
        // timeout — one run sat like that for nine hours.
        let stranded =
            "no attempts left on this node; GitHub is still waiting for a runner and will "
            + "keep this job queued until its own timeout"
        await recordEvent(job.id, RunEventName.jobFailed, stranded)
        Log.error("\(job.repo) #\(job.id): \(stranded)")

        guard config.github.cancelRunWhenExhausted else { return }
        guard let runID = job.workflowRunID.flatMap(Int64.init) else { return }

        // Cancelling is a whole-run operation — GitHub has no per-job cancel —
        // so it is only safe while nothing else in the run is working. A
        // sibling mid-build on the other platform must not be killed to tidy
        // up after this one; the run gets left alone and reconsidered on a
        // later pass, once that sibling has finished.
        if let busy = await siblingInProgress(repo: job.repo, runID: runID, excluding: job.id) {
            let reason =
                "leaving \(job.repo) run \(runID) alone: \"\(busy)\" is still running in it, "
                + "and GitHub can only cancel the whole run"
            await recordEvent(job.id, RunEventName.jobFailed, reason)
            Log.warn(reason)
            return
        }

        do {
            try await github.cancelRun(repo: job.repo, runID: runID)
            Log.warn("cancelled \(job.repo) run \(runID) — no attempts left for job \(job.id)")
            await recordEvent(
                job.id, RunEventName.jobCancelled,
                "cancelled workflow run \(runID) on GitHub; nothing else in it was running")
        } catch {
            Log.error("could not cancel run \(runID): \(error.localizedDescription)")
        }
    }

    /// The name of a sibling job that is currently working, if there is one.
    ///
    /// Errs towards leaving the run alone: if GitHub cannot be asked, we
    /// cannot know that cancelling is safe, and killing someone's build to
    /// tidy up is worse than leaving a job queued.
    private func siblingInProgress(repo: String, runID: Int64, excluding jobID: String) async -> String? {
        guard let siblings = try? await github.jobs(repo: repo, runID: runID) else {
            return "another job (GitHub could not be asked)"
        }
        return siblings.first { String($0.id) != jobID && $0.isInProgress }?.name
    }

    /// Append an event, which must never be able to fail anything.
    func recordEvent(_ jobID: String, _ event: String, _ detail: String?) async {
        try? await store.appendEvent(jobID: jobID, event: event, detail: detail)
    }

    /// Jobs still waiting here that GitHub finished without us.
    ///
    /// Worth its own pass: dispatching one of these provisions an entire VM for
    /// a job that no longer exists, which then waits out the full job timeout.
    /// Cheaper to notice before the clone than after.
    private func retireAbandonedQueuedJobs(stillQueued: [String: Set<String>]) async {
        let queued = (try? await store.jobs(status: .queued, limit: 100)) ?? []
        for job in queued {
            // Only judge a job against a repo that answered this cycle.
            guard let live = stillQueued[job.repo], !live.contains(job.id) else { continue }
            guard let reason = await retirementReason(for: job) else { continue }
            Log.info("dropping queued job \(job.id): \(reason)")
            await recordEvent(job.id, RunEventName.jobCancelled, reason)
            try? await store.updateJobStatus(
                id: job.id, status: .cancelled, exitReason: reason, completedAt: Date())
        }
    }

    /// Why this queued job should never be dispatched, or `nil` to keep it.
    ///
    /// Broader than `abandonmentReason`: nothing has been provisioned yet, so
    /// any finished job is one there is no point starting a VM for.
    private func retirementReason(for job: Job) async -> String? {
        guard let jobID = Int64(job.id) else { return nil }
        do {
            let remote = try await github.job(repo: job.repo, jobID: jobID)
            guard remote.isCompleted else { return nil }
            return "GitHub \(remote.conclusion ?? "finished") this job before it started here"
        } catch let error as GitHubError where error.statusCode == 404 {
            return "this job no longer exists on GitHub"
        } catch {
            return nil
        }
    }
}

/// Letting go of work a person has withdrawn.
///
/// Separate from the GitHub-driven path above because the judgement is
/// different, not just the trigger. That path only ever releases jobs GitHub
/// has already finished with, so it can be sure nothing is lost. This one is
/// asked to stop work GitHub still wants, and the honest consequence — the job
/// is not cancelled on GitHub, only here — has to be reported rather than
/// hidden.
extension NodeAgent {
    /// What happened when someone asked for a job to be stopped.
    public enum CancelOutcome: Sendable, Equatable {
        /// It was running here; its environment is being torn down.
        case stopped
        /// It was not running here, so it was recorded as cancelled outright.
        ///
        /// Either it was still queued, or it is a job left `running` by a
        /// daemon that died — there is no task to cancel in either case.
        case dropped
        /// No job with that id.
        case notFound
        /// Already over, so there is nothing to stop.
        case alreadyFinished(JobStatus)
    }

    /// Stop running a job because a person asked.
    ///
    /// This releases the node's slot; it does not cancel the job on GitHub.
    /// GitHub has no per-job cancel — the only endpoint cancels the whole
    /// workflow run, taking the job's siblings with it, including ones running
    /// happily on the other platform. Doing that on a single job's behalf is
    /// too destructive to infer from "stop this one", so the job is simply
    /// abandoned here and left to GitHub's own timeout.
    ///
    /// The cancellation sticks. Discovery skips ids it has already recorded,
    /// and `requeueJob` refuses a cancelled job, so the poll loop will not pick
    /// this up again however long GitHub goes on offering it. Running it after
    /// all is an explicit retry.
    ///
    /// - Parameters:
    ///   - jobID: The job to stop.
    ///   - reason: Why, recorded in the event log and on the job itself.
    /// - Returns: What was actually done.
    public func cancel(jobID: String, reason: String) async -> CancelOutcome {
        guard let job = try? await store.job(id: jobID) else { return .notFound }
        guard !job.status.isTerminal else { return .alreadyFinished(job.status) }

        if runningJobs[jobID] != nil {
            // Teardown, slot accounting and the terminal write all happen in
            // `abandon` — the same path GitHub-driven cancellation takes, for
            // the same reason: a cancelled task cannot write to the store, so
            // the bookkeeping has to live outside it.
            await abandon(job, reason: reason)
            return .stopped
        }

        await recordEvent(jobID, RunEventName.jobCancelled, reason)
        try? await store.updateJobStatus(
            id: jobID, status: .cancelled, exitReason: reason, completedAt: Date())
        Log.info("job \(jobID) cancelled: \(reason)")
        return .dropped
    }
}
