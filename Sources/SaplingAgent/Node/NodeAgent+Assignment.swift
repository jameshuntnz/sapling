import Foundation
import SaplingCore

/// Learning which GitHub job each of this node's runners actually took.
extension NodeAgent {
    /// Records, for every runner this node has in flight, the job GitHub gave
    /// it — which is not necessarily the job it was started for.
    ///
    /// - Parameter assigned: In-progress jobs from this poll, keyed by runner.
    func recordAssignments(_ assigned: [String: WorkflowJob]) async {
        for (jobID, runnerName) in runnerNames {
            guard let remote = assigned[runnerName] else { continue }
            try? await store.setJobAssignment(
                id: jobID, jobID: String(remote.id), runID: String(remote.runId))
        }
    }
    /// Whether this job's runner is known to have taken a different job.
    ///
    /// The runner's own "Running job:" line arrives before any poll can record
    /// the assignment. It carries only a name, which other runs share, so a
    /// matching name settles nothing. A JIT runner takes one job and exits, so
    /// one that has taken a job is never idle again.
    func hasTakenAnotherJob(_ job: Job) async -> Bool {
        if let assigned = job.assignedJobID { return assigned != job.id }
        guard let announced = await runnerAnnouncements[job.id]?.jobName else { return false }
        return announced != job.name
    }

    /// Deregisters a job's runner if it is idle, so it can be stopped safely.
    ///
    /// GitHub refuses to delete a runner that has a job, and cannot give one to
    /// a runner it has deleted. Reading `busy` alone would leave a gap between
    /// asking and stopping.
    ///
    /// - Parameter job: The job the runner was started for.
    /// - Returns: `false` if the runner has a job, or GitHub could not say.
    func retireIdleRunner(of job: Job) async -> Bool {
        // Not minted yet, so there is nothing GitHub could have given a job.
        guard let name = runnerNames[job.id] else { return true }
        do {
            guard let runner = try await github.runner(repo: job.repo, name: name) else { return true }
            guard !runner.busy else { return false }
            try await github.deleteRunner(repo: job.repo, runnerID: runner.id)
            return true
        } catch let error as GitHubError where error.statusCode == 404 {
            return true
        } catch {
            Log.info("job \(job.id): keeping runner \(name): \(error.localizedDescription)")
            return false
        }
    }
}
